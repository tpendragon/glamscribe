"""Export PP-DocLayoutV3 to ONNX for in-process use from Elixir (Ortex).

Like router/export_uint8.py, the graph takes raw uint8 pixels so callers do no
float math: input `image` is a decoded RGB page, uint8 NHWC [1, H, W, 3] of
any size. Inside the graph:

  * bicubic resize to 800x800, /255 -- bit-exact with what
    PPDocLayoutV3ImageProcessor does (see `resize_axis`)
  * the model
  * the cheap tensor parts of post_process_object_detection

Outputs (batch of 1, 300 queries, 25 classes):

  scores       [1, 300, 25]  sigmoid(class logits)
  boxes        [1, 300, 4]   x1, y1, x2, y2 normalised to 0..1
  order_votes  [1, 300]      reading-order votes; a query's rank in the page
                             order is its rank by ascending votes (this is what
                             the HF processor's `_get_order_seqs` computes)

Top-k / threshold / dedupe / ordering live in lib/glam_scribe/layout_model.ex.
The mask head (polygons) is not exported.

Regenerate (CPU only, ~1 min; needs onnx + onnxruntime in the venv:
`uv pip install --python model_server/.venv/bin/python onnx onnxruntime`):

    model_server/.venv/bin/python model_server/scripts/export_layout_onnx.py

Writes model_server/models/pp_doclayout_v3.onnx (~130 MB, gitignored) and
compares ONNX Runtime with PyTorch on a few eval images (pass image paths to
check others).
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

os.environ.setdefault("CUDA_VISIBLE_DEVICES", "")

import numpy as np
import torch
import torch.nn.functional as F
from PIL import Image
from transformers import AutoImageProcessor, AutoModelForObjectDetection

ROOT = Path(__file__).resolve().parents[2]
MODEL_ID = os.environ.get("LAYOUT_MODEL", "PaddlePaddle/PP-DocLayoutV3_safetensors")
OUT = Path(os.environ.get("LAYOUT_ONNX", ROOT / "model_server/models/pp_doclayout_v3.onnx"))
SIZE = 800


def resize_axis(x: torch.Tensor, axis: int, n_out: int = SIZE) -> torch.Tensor:
    """Bicubic-resize one axis of a uint8-valued float tensor, bit-exact with
    torch's native uint8 CPU kernel, which the HF processor uses
    (torchvision resize, antialias=False). That kernel is separable (width
    pass, then height pass, rounding to uint8 in between) and uses int16
    fixed-point weights; plain float bicubic differs by +-1 on ~20% of pixels,
    which visibly moves detections on some pages.

    Per output pixel: 4 taps (edge-clamped) with Keys cubic weights (a=-0.75),
    weights scaled by 2^p and rounded, where p is the largest precision with
    the biggest weight still fitting in int16; result (acc + 2^(p-1)) >> p.
    """
    a = -0.75
    n_in = x.shape[axis]
    src = (torch.arange(n_out, dtype=torch.float64) + 0.5) * (n_in / torch.tensor(n_out, dtype=torch.float64)) - 0.5
    i0 = src.floor()
    t = src - i0

    def cubic(d):
        d = d.abs()
        near = ((a + 2) * d - (a + 3)) * d * d + 1
        far = (((d - 5) * d + 8) * d - 4) * a
        return torch.where(d < 1, near, torch.where(d < 2, far, torch.zeros_like(d)))

    ws = torch.stack([cubic(k - t) for k in (-1, 0, 1, 2)])  # [4, n_out]
    max_w = ws.max()
    bits = torch.arange(22, dtype=torch.float64)
    p = ((0.5 + max_w * torch.pow(2.0, bits + 1)).floor() < 2**15).sum().to(torch.float64)
    scaled = ws * torch.pow(2.0, p)
    q = (scaled.sign() * (scaled.abs() + 0.5).floor()).to(torch.float32)

    acc = 0
    for k in range(4):
        idx = (i0 + (k - 1)).clamp(min=0).to(torch.int64)
        idx = torch.minimum(idx, torch.as_tensor(n_in, dtype=torch.int64) - 1)
        shape = [1] * x.dim()
        shape[axis] = n_out
        acc = acc + x.index_select(axis, idx) * q[k].reshape(shape)
    half = torch.pow(2.0, p - 1).to(torch.float32)
    return ((acc + half) / torch.pow(2.0, p).to(torch.float32)).floor().clamp(0, 255)


def preprocess(image: torch.Tensor) -> torch.Tensor:
    """uint8 NHWC page -> float NCHW 800x800 in 0..1 (the HF processor, in-graph)."""
    x = image.permute(0, 3, 1, 2).to(torch.float32)
    x = resize_axis(x, 3)
    x = resize_axis(x, 2)
    return x / 255.0


class Exported(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, image):
        x = preprocess(image)
        out = self.model(pixel_values=x)

        scores = out.logits.sigmoid()
        c, wh = out.pred_boxes.split(2, dim=-1)
        boxes = torch.cat([c - 0.5 * wh, c + 0.5 * wh], dim=-1)

        s = out.order_logits.sigmoid()
        votes = s.triu(diagonal=1).sum(dim=1) + (1.0 - s.transpose(1, 2)).tril(diagonal=-1).sum(dim=1)
        return scores, boxes, votes


def float32_trig(model) -> None:
    """The positional embedding does Sin/Cos in float64, which the ONNX Runtime
    bundled with Ortex has no CPU kernel for. Compute them in float32 (as the
    HF code itself does on MPS) by wrapping each in Casts."""
    from onnx import TensorProto, helper, shape_inference

    inferred = shape_inference.infer_shapes(model)
    types = {v.name: v.type.tensor_type.elem_type for v in inferred.graph.value_info}
    nodes = []
    for n in model.graph.node:
        if n.op_type in ("Sin", "Cos") and types.get(n.input[0]) == TensorProto.DOUBLE:
            x, y = n.input[0], n.output[0]
            nodes += [
                helper.make_node("Cast", [x], [y + "_in_f32"], to=TensorProto.FLOAT),
                helper.make_node(n.op_type, [y + "_in_f32"], [y + "_f32"]),
                helper.make_node("Cast", [y + "_f32"], [y], to=TensorProto.DOUBLE),
            ]
        else:
            nodes.append(n)
    del model.graph.node[:]
    model.graph.node.extend(nodes)


def torch_reference(processor, model, img: Image.Image):
    """The same three tensors, computed the way model_server/layout.py does."""
    inputs = processor(images=img, return_tensors="pt")
    out = model(**inputs)
    c, wh = out.pred_boxes.split(2, dim=-1)
    s = out.order_logits.sigmoid()
    votes = s.triu(diagonal=1).sum(dim=1) + (1.0 - s.transpose(1, 2)).tril(diagonal=-1).sum(dim=1)
    return out.logits.sigmoid(), torch.cat([c - 0.5 * wh, c + 0.5 * wh], dim=-1), votes


def main(check_images: list[Path]):
    torch.set_grad_enabled(False)
    processor = AutoImageProcessor.from_pretrained(MODEL_ID)
    model = AutoModelForObjectDetection.from_pretrained(MODEL_ID).eval().to("cpu")
    wrapped = Exported(model).eval()

    OUT.parent.mkdir(parents=True, exist_ok=True)
    dummy = torch.randint(0, 256, (1, 1000, 760, 3), dtype=torch.uint8)
    torch.onnx.export(
        wrapped,
        (dummy,),
        str(OUT),
        input_names=["image"],
        output_names=["scores", "boxes", "order_votes"],
        dynamic_axes={"image": {1: "height", 2: "width"}},
        opset_version=17,
        dynamo=False,
    )
    import onnx

    graph = onnx.load(str(OUT))
    float32_trig(graph)
    onnx.checker.check_model(graph)
    onnx.save(graph, str(OUT))
    print(f"wrote {OUT} ({OUT.stat().st_size / 1e6:.0f} MB)")

    import onnxruntime as ort

    sess = ort.InferenceSession(str(OUT), providers=["CPUExecutionProvider"])
    for path in check_images:
        img = Image.open(path).convert("RGB")
        x = np.asarray(img)[None]
        onnx_out = sess.run(None, {"image": x})
        # same graph in torch: isolates export error from preprocessing error
        same_pre = [t.numpy() for t in wrapped(torch.from_numpy(x.copy()))]
        hf = [t.numpy() for t in torch_reference(processor, model, img)]
        print(f"{path.name} {img.size}  onnx~torch: {compare(same_pre, onnx_out)}  onnx~hf-processor: {compare(hf, onnx_out)}")


def detections(out, threshold=0.3):
    """(label, score, box) of queries above threshold, in predicted reading order."""
    scores, boxes, votes = (o[0] for o in out)
    best = scores.max(-1)
    keep = np.where(best >= threshold)[0]
    keep = keep[np.argsort(votes[keep], kind="stable")]
    return [(int(scores[k].argmax()), float(best[k]), boxes[k]) for k in keep]


def compare(ref, got) -> str:
    """Raw max-abs over all 300 queries is meaningless (low-score queries get
    permuted by tiny numeric differences in the encoder's top-k), so compare
    detections: each reference detection is matched to the nearest box with the
    same label; report max score / box diff (box in px at 1000px) and whether
    the reading order is identical (near-tied votes can swap neighbours)."""
    a, b = detections(ref), detections(got)
    if len(a) != len(b):
        return f"count {len(a)} vs {len(b)}"
    if not a:
        return "n=0"
    match, ds, db = [], 0.0, 0.0
    for lab, score, box in a:
        same = [j for j, d in enumerate(b) if d[0] == lab] or [None]
        j = min(same, key=lambda j: np.inf if j is None else float(np.abs(b[j][2] - box).max()))
        if j is None:
            return "labels differ"
        match.append(j)
        ds = max(ds, abs(score - b[j][1]))
        db = max(db, float(np.abs(b[j][2] - box).max()) * 1000)
    return f"n={len(a)} max|dscore|={ds:.1e} max|dbox|={db:.2f}px order-identical={match == sorted(match)}"

if __name__ == "__main__":
    imgs = [Path(p) for p in sys.argv[1:]] or sorted((ROOT / "evals/images").glob("*.jpg"))[::10]
    main(imgs)
