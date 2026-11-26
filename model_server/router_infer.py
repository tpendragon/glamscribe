"""Page-type router (ONNX) inference, following router/model/labels.json exactly."""
from __future__ import annotations

import json
import math
import os
import time
from pathlib import Path

import numpy as np
from PIL import Image

ROUTER_DIR = Path(os.environ.get("ROUTER_DIR", Path(__file__).resolve().parent.parent / "router" / "model"))


class Router:
    def __init__(self, model_dir: Path = ROUTER_DIR):
        import onnxruntime as ort

        self.spec = json.loads((model_dir / "labels.json").read_text())
        self.session = ort.InferenceSession(str(model_dir / self.spec["model"]), providers=["CPUExecutionProvider"])
        pp = self.spec["preprocessing"]
        self.size = pp["size"]
        self.mean = np.array(pp["mean"], dtype=np.float32)
        self.std = np.array(pp["std"], dtype=np.float32)
        self.pad = tuple(pp["pad_rgb"])
        self.outputs = {o["name"]: o for o in self.spec["outputs"]}

    def preprocess(self, img: Image.Image) -> np.ndarray:
        img = img.convert("RGB")
        w, h = img.size
        s = self.size / max(w, h)
        nw, nh = max(1, round(w * s)), max(1, round(h * s))
        img = img.resize((nw, nh), Image.BILINEAR)
        canvas = Image.new("RGB", (self.size, self.size), self.pad)
        canvas.paste(img, (math.floor((self.size - nw) / 2), math.floor((self.size - nh) / 2)))
        x = np.asarray(canvas, dtype=np.float32) / 255.0
        x = (x - self.mean) / self.std
        return x.transpose(2, 0, 1)[None, ...].astype(np.float32)

    def predict(self, img: Image.Image) -> dict:
        t0 = time.perf_counter()
        names = [o.name for o in self.session.get_outputs()]
        vals = self.session.run(names, {self.spec["input"]["name"]: self.preprocess(img)})
        raw = {n: v[0] for n, v in zip(names, vals)}
        out = {"elapsed_ms": round((time.perf_counter() - t0) * 1000, 1), "probs": {}}

        def softmax(v):
            v = np.asarray(v, dtype=np.float64)
            # single-label heads may already be probabilities; normalize defensively
            if v.min() >= 0 and abs(v.sum() - 1) < 1e-3:
                return v
            e = np.exp(v - v.max())
            return e / e.sum()

        for name, o in self.outputs.items():
            v = raw[name]
            if o["type"] == "multi_label":
                out["probs"][name] = {c: float(p) for c, p in zip(o["classes"], v)}
            elif o["type"] == "binary":
                out["probs"][name] = float(np.asarray(v).reshape(-1)[0])
            else:
                p = softmax(v)
                out["probs"][name] = {str(c): float(x) for c, x in zip(o["classes"], p)}

        P = out["probs"]
        has_text = P["has_text"] >= self.outputs["has_text"].get("threshold", 0.5)
        thr = self.outputs["scripts"]["threshold"]
        scripts = [c for c, p in P["scripts"].items() if c != "none" and p >= thr]
        if not has_text:
            scripts = ["none"]
        elif not scripts:
            scripts = [max(((c, p) for c, p in P["scripts"].items() if c != "none"), key=lambda t: t[1])[0]]

        def top(name):
            c, p = max(P[name].items(), key=lambda t: t[1])
            return c, p

        material, material_p = top("material")
        layout, layout_p = top("layout")
        orient, orient_p = top("orientation")
        rotate = int(orient) if (int(orient) != 0 and orient_p >= 0.9 and "hebrew" not in scripts) else 0
        out.update(
            scripts=scripts,
            has_text=bool(has_text),
            material=material,
            material_p=round(material_p, 3),
            layout=layout,
            layout_p=round(layout_p, 3),
            orientation=int(orient),
            orientation_p=round(orient_p, 3),
            rotate=rotate,
            rotated_text=P["rotated_text"] >= self.outputs["rotated_text"].get("threshold", 0.5),
        )
        return out
