#!/usr/bin/env python3
"""Export a trained router checkpoint to ONNX + labels.json and verify with onnxruntime.

Usage (from router/):
  .venv/bin/python export.py weights/mobilenetv4_conv_small_384_all.pt

Writes model/router.onnx (opset 17, dynamic batch, outputs are PROBABILITIES:
sigmoid for multi-label/binary heads, softmax for single-label heads) and model/labels.json.
"""
import argparse
import glob
import json
import os
import time

import numpy as np
import onnxruntime as ort
import torch
import torch.nn as nn
from PIL import Image

from label import SCRIPTS, MATERIALS, LAYOUTS
from train import HEADS, Router, letterbox, to_tensor, load_thumb

ROOT = os.path.dirname(os.path.abspath(__file__))
MODEL_DIR = os.path.join(ROOT, "model")


class ProbRouter(nn.Module):
    def __init__(self, router):
        super().__init__()
        self.r = router

    def forward(self, x):
        s, m, l, h, r, o = self.r(x)
        return (torch.sigmoid(s), torch.softmax(m, -1), torch.softmax(l, -1),
                torch.sigmoid(h), torch.sigmoid(r), torch.softmax(o, -1))


def labels_json(ck, metrics):
    size = ck["size"]
    thr = ck["thresholds"]
    return {
        "model": "router.onnx",
        "arch": ck["arch"],
        "input": {
            "name": "image", "dtype": "float32", "layout": "NCHW", "shape": ["N", 3, size, size],
            "channel_order": "RGB",
        },
        "preprocessing": {
            "steps": [
                "decode image, convert to 8-bit RGB (drop alpha, expand grayscale)",
                "optional: if max(w,h) > 512, downscale so max(w,h) == 512 (training thumbnails are IIIF !512,512; "
                "the model was trained on <=512px images, so feed it the same 512px thumbnail if available)",
                f"letterbox to {size}x{size}: s = {size}/max(w,h); nw = round(w*s), nh = round(h*s) (min 1); "
                "bilinear resize to (nw, nh); paste onto a canvas filled with pad_rgb at "
                f"x = floor(({size}-nw)/2), y = floor(({size}-nh)/2). No center-crop: the whole page is kept.",
                "x = pixel/255.0; x = (x - mean) / std per channel; HWC -> CHW; stack to NCHW",
            ],
            "resize_policy": "letterbox",
            "size": size,
            "interpolation": "bilinear",
            "pad_rgb": list(ck["pad_rgb"]),
            "mean": list(ck["mean"]),
            "std": list(ck["std"]),
            "scale": 1 / 255.0,
        },
        "outputs": [
            {"name": "scripts", "type": "multi_label", "activation": "sigmoid (applied in graph)",
             "classes": SCRIPTS, "threshold": thr["scripts"]},
            {"name": "material", "type": "single_label", "activation": "softmax (applied in graph)",
             "classes": MATERIALS},
            {"name": "layout", "type": "single_label", "activation": "softmax (applied in graph)",
             "classes": LAYOUTS},
            {"name": "has_text", "type": "binary", "activation": "sigmoid (applied in graph)",
             "shape": ["N", 1], "threshold": thr["has_text"]},
            {"name": "rotated_text", "type": "binary", "activation": "sigmoid (applied in graph)",
             "shape": ["N", 1], "threshold": thr["rotated_text"]},
            {"name": "orientation", "type": "single_label", "activation": "softmax (applied in graph)",
             "classes": [0, 90, 180, 270],
             "meaning": "degrees the input image is rotated CLOCKWISE from upright; to fix, rotate it "
                        "counter-clockwise by that amount (e.g. 90 -> rotate 90 ccw / 270 cw)"},
        ],
        "decoding_rules": [
            "scripts = classes (excluding 'none') with p >= threshold",
            "has_text = p(has_text) >= threshold; if false -> scripts = ['none'] (material/layout argmax still reported)",
            "if has_text and no script passes the threshold -> scripts = [argmax over classes excluding 'none']",
            "orientation = argmax; if != 0 with p >= 0.9, rotate the page upright before OCR (and optionally re-run the router)",
            "CAVEAT: orientation is unreliable for Hebrew (few training pages): upright Hebrew pages are often predicted 180 "
            "with high confidence. Do not auto-rotate when 'hebrew' is among the predicted scripts.",
            "material, layout = argmax; consider falling back to a generic pipeline when max prob < 0.5",
        ],
        "metrics": metrics,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ckpt")
    ap.add_argument("--metrics", default=None, help="metrics json to embed (default: <ckpt>.metrics.json)")
    a = ap.parse_args()
    ck = torch.load(a.ckpt, map_location="cpu", weights_only=False)
    size = ck["size"]
    model = Router(ck["arch"], pretrained=False)
    model.load_state_dict(ck["state_dict"])
    model.eval()
    pm = ProbRouter(model).eval()
    os.makedirs(MODEL_DIR, exist_ok=True)
    out = os.path.join(MODEL_DIR, "router.onnx")
    names = list(HEADS)
    dummy = torch.randn(2, 3, size, size)
    torch.onnx.export(pm, dummy, out, input_names=["image"], output_names=names, opset_version=17,
                      dynamic_axes={"image": {0: "N"}, **{n: {0: "N"} for n in names}}, dynamo=False)
    mpath = a.metrics or a.ckpt.replace(".pt", ".metrics.json")
    metrics = {}
    if os.path.exists(mpath):
        m = json.load(open(mpath))
        metrics = {"heldout": m.get("heldout"), "eval_pages": m.get("eval_pages"), "params": m.get("params")}
    json.dump(labels_json(ck, metrics), open(os.path.join(MODEL_DIR, "labels.json"), "w"), indent=1)
    print(f"wrote {out} ({os.path.getsize(out)/1e6:.2f} MB)")

    # ---- verify on 10 images
    imgs = sorted(glob.glob(os.path.join(ROOT, "data", "images", "*.jpg")))[::180][:10]
    x = torch.stack([to_tensor(letterbox(load_thumb(p), size)) for p in imgs])
    with torch.no_grad():
        ref = [t.numpy() for t in pm(x)]
    so = ort.SessionOptions()
    sess = ort.InferenceSession(out, so, providers=["CPUExecutionProvider"])
    got = sess.run(None, {"image": x.numpy()})
    maxdiff = max(float(np.abs(r - g).max()) for r, g in zip(ref, got))
    print(f"max |torch - onnx| over 10 images, all heads: {maxdiff:.2e}")
    assert maxdiff < 1e-3, "ONNX mismatch"
    agree = all((np.argmax(r, -1) == np.argmax(g, -1)).all() for r, g in zip(ref[1:3] + ref[5:], got[1:3] + got[5:]))
    print("argmax agreement material/layout/orientation:", agree)

    # ---- CPU latency
    for threads in (1, 4):
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        s = ort.InferenceSession(out, so, providers=["CPUExecutionProvider"])
        xi = x[:1].numpy()
        for _ in range(5):
            s.run(None, {"image": xi})
        t0 = time.time()
        n = 30
        for _ in range(n):
            s.run(None, {"image": xi})
        print(f"CPU latency batch=1 threads={threads}: {(time.time()-t0)/n*1000:.1f} ms/image")
    t0 = time.time()
    for p in imgs:
        letterbox(load_thumb(p), size)
    print(f"python preprocessing: {(time.time()-t0)/len(imgs)*1000:.1f} ms/image")


if __name__ == "__main__":
    main()
