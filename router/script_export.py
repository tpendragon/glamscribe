#!/usr/bin/env python3
"""Export the crop script model to ONNX and write its spec (see SCRIPT_MODEL.md).

  .venv/bin/python script_export.py weights/scr_mnv4s.pt [--fp16]

Writes model/script_crops.onnx (input "crops": uint8 [N,224,224,3]; outputs
"script" [N,14] and "orientation" [N,4], already softmaxed) and
model/script_labels.json (classes, window geometry, vote thresholds). Checks
onnxruntime parity with torch on the eval pages, page by page.
"""
import argparse
import json
import os
import sys
import time

import numpy as np
import onnxruntime as ort
import torch
from PIL import Image

ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, ROOT)
import script_infer as si  # noqa: E402
from script_train import CropNet  # noqa: E402

MODEL = os.path.join(ROOT, "model")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ckpt")
    ap.add_argument("--fp16", action="store_true", help="store weights as fp16 (half the size)")
    a = ap.parse_args()
    ck = torch.load(a.ckpt, map_location="cpu")
    model = CropNet(ck["arch"], pretrained=False)
    model.load_state_dict(ck["state"])
    model.eval()

    out = os.path.join(MODEL, "script_crops.onnx")
    x = torch.randint(0, 255, (2, si.WIN, si.WIN, 3), dtype=torch.uint8)
    torch.onnx.export(model, (x,), out, input_names=["crops"], output_names=["script", "orientation"],
                      dynamic_axes={"crops": {0: "N"}, "script": {0: "N"}, "orientation": {0: "N"}},
                      opset_version=17, dynamo=False)
    if a.fp16:
        import onnx
        from onnxruntime.transformers.float16 import convert_float_to_float16
        m = convert_float_to_float16(onnx.load(out), keep_io_types=True)
        onnx.save(m, out)
    print(f"{out}: {os.path.getsize(out) / 1e6:.1f} MB")

    sess = ort.InferenceSession(out, providers=["CPUExecutionProvider"])

    def run_ort(b):
        return sess.run(None, {"crops": b})

    def run_torch(b):
        with torch.no_grad():
            s, o = model(torch.from_numpy(b))
        return s.numpy(), o.numpy()

    imgs = sorted(f for f in os.listdir(os.path.join(os.path.dirname(ROOT), "evals", "images")))
    same, dt, maxdiff = 0, [], 0.0
    for f in imgs:
        img = Image.open(os.path.join(os.path.dirname(ROOT), "evals", "images", f))
        w = si.windows(img)
        t0 = time.perf_counter()
        so, oo = run_ort(w)
        dt.append(time.perf_counter() - t0)
        st, ot = run_torch(w)
        maxdiff = max(maxdiff, float(np.abs(so - st).max()))
        a1, a2 = si.aggregate(so, oo), si.aggregate(st, ot)
        same += a1["scripts"] == a2["scripts"] and a1["orientation"] == a2["orientation"]
    print(f"parity: {same}/{len(imgs)} pages same decision, max |dp| {maxdiff:.4f}; "
          f"ORT CPU {np.mean(dt) * 1000:.0f} ms/page (mean {len(w)} windows)")

    spec = {
        "model": "script_crops.onnx",
        "arch": ck["arch"],
        "input": {"name": "crops", "dtype": "uint8", "layout": "NHWC", "shape": ["N", si.WIN, si.WIN, 3],
                  "normalisation": "inside the graph"},
        "outputs": {"script": si.CLASSES, "orientation": si.ORIENT},
        "windows": {
            "size": si.WIN, "scales": list(si.SCALES), "pad_rgb": list(si.PAD),
            "steps": [
                "for each scale S: resize the page (bilinear) so max(w,h) == S, rounding each side",
                "if either side < size, paste at (0,0) onto a white canvas at least size x size",
                "offsets per axis: n <= size -> [0]; else k = ceil(n/size), "
                "offset_i = floor(i*(n-size)/(k-1) + 0.5) for i in 0..k-1",
                "windows = all (y, x) offset pairs, row-major, fine scale first",
            ],
        },
        "vote": {
            "text_min": si.TEXT_MIN, "min_text_windows": si.MIN_TEXT_WINDOWS, "share_min": si.SHARE_MIN,
                 "rotate_votes": si.ROTATE_VOTES,
            "steps": [
                "text_w = 1 - p(none); keep windows with text_w >= text_min",
                "fewer than min_text_windows kept -> has_text=false, scripts=[none]",
                "per kept window: drop none, renormalise; share = sum(text_w * p) / sum(text_w)",
                "scripts = classes with share >= share_min, by share; if none pass, the top class",
                "class 'kana' means Japanese text: report it as han + kana",
                "orientation = argmax over sum(text_w * log(p_orient + 1e-6))",
                "orientation_votes = sum(text_w where the window's argmax == orientation) / sum(text_w)",
                "rotate = orientation if orientation != 0 and orientation_votes >= rotate_votes, else 0",
            ],
        },
    }
    with open(os.path.join(MODEL, "script_labels.json"), "w") as f:
        json.dump(spec, f, indent=1)


if __name__ == "__main__":
    main()
