#!/usr/bin/env python3
"""Tune the page vote on held-out VALIDATION pages (never the eval pages), then
report the eval pages once with the chosen setting (see SCRIPT_MODEL.md).

  .venv/bin/python script_tune.py weights/scr_mnv4s.pt
"""
import itertools
import json
import os
import sys

import numpy as np
import torch
from PIL import Image

ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, ROOT)
import script_infer as si  # noqa: E402
from script_train import IMAGES, CropNet, build_pages, eval_pages  # noqa: E402


def main():
    ck = torch.load(sys.argv[1], map_location="cpu")
    dev = "mps" if torch.backends.mps.is_available() else "cpu"
    model = CropNet(ck["arch"], pretrained=False)
    model.load_state_dict(ck["state"])
    model.to(dev).eval()

    def run(b):
        with torch.no_grad():
            s, o = model(torch.from_numpy(b).to(dev))
        return s.cpu().numpy(), o.cpu().numpy()

    pages, _ = build_pages()
    val = [p for p in pages if p["split"] == "val"]
    cache = []
    for p in val:
        sp, op = run(si.windows(Image.open(os.path.join(IMAGES, p["id"] + ".jpg"))))
        want = {"none"} if p["label"] == "none" else set(si.to_router_scripts([p["label"]]))
        cache.append((sp, op, want))
    grid = list(itertools.product([0.5, 0.7], [0.15, 0.25, 0.35], [2, 4]))
    res = []
    for tm, sm, mw in grid:
        ok = sum(set(si.to_router_scripts(si.aggregate(sp, op, tm, sm, mw)["scripts"])) == w for sp, op, w in cache)
        res.append((ok / len(cache), tm, sm, mw))
    res.sort(reverse=True)
    for r in res[:6]:
        print("val pages %.3f  text_min=%s share_min=%s min_windows=%s" % r)
    _, tm, sm, mw = res[0]
    hits, n, base, _ = eval_pages(model, dev, verbose=True, text_min=tm, share_min=sm, min_windows=mw)
    print(f"chosen on val ({len(cache)} pages): text_min={tm} share_min={sm} min_windows={mw} -> "
          f"eval pages {hits}/{n}, 40-key {base}/40")


if __name__ == "__main__":
    main()
