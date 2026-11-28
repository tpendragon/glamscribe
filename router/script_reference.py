#!/usr/bin/env python3
"""Decisions of model/script_crops.onnx on every eval page, as the reference the
browser and Elixir ports are checked against (browser_worker/bench_script.mjs,
test/ocr_runner/script_model_parity_test.exs).

  .venv/bin/python script_reference.py  -> ../browser_worker/results/script_python.json
"""
import json
import os
import sys

import onnxruntime as ort
from PIL import Image

ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, ROOT)
import script_infer as si  # noqa: E402

E = os.path.join(os.path.dirname(ROOT), "evals", "images")
sess = ort.InferenceSession(os.path.join(ROOT, "model", "script_crops.onnx"), providers=["CPUExecutionProvider"])
out = []
for f in sorted(os.listdir(E)):
    r = si.predict(Image.open(os.path.join(E, f)), lambda b: sess.run(None, {"crops": b}))
    out.append({"page": f[:-4], **{k: r[k] for k in ("router_scripts", "scripts", "shares", "has_text", "orientation",
                                                     "orientation_votes", "rotate", "text_windows", "windows")}})
json.dump(out, open(os.path.join(os.path.dirname(ROOT), "browser_worker", "results", "script_python.json"), "w"), indent=1)
print(len(out), "pages")
