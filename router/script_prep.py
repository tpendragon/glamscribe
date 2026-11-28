#!/usr/bin/env python3
"""Prepare the script-crop training data (see SCRIPT_MODEL.md).

  teacher  - ask a VLM (Ollama, default qwen3.5:4b, prompt v5) for each sampled
             page's scripts. Pages are kept only when it agrees with the
             catalogue-language label, so covers, blank leaves and Latin front
             matter don't teach the wrong script.
             Run with router/.venv:   .venv/bin/python script_prep.py teacher
  layout   - PP-DocLayoutV3 regions for each page, so training crops come from
             text (and "none" crops from everything else).
             Run with model_server/.venv (needs transformers):
             ../model_server/.venv/bin/python script_prep.py layout

Both are resumable and append to data/script/{teacher,layout}.jsonl.
"""
import argparse
import concurrent.futures as cf
import json
import os
import sys
import threading

ROOT = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(ROOT, "data", "script")
IMAGES = os.path.join(OUT, "images")
LOCK = threading.Lock()


def pages():
    return [json.loads(l) for l in open(os.path.join(OUT, "pages.jsonl"))]


def done(name):
    path = os.path.join(OUT, name)
    return {json.loads(l)["id"] for l in open(path)} if os.path.exists(path) else set()


def append(name, rec):
    with LOCK, open(os.path.join(OUT, name), "a") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")


def cmd_teacher(a):
    sys.path.insert(0, ROOT)
    from label import ask

    have = done("teacher.jsonl")
    todo = [p for p in pages() if p["id"] not in have]
    print(f"teacher: {len(todo)} to label", file=sys.stderr)

    def one(p):
        try:
            r, dt = ask(a.model, "v5", os.path.join(IMAGES, p["id"] + ".jpg"))
        except Exception as e:  # noqa: BLE001
            print(f"  {p['id']}: {e}", file=sys.stderr)
            return
        append("teacher.jsonl", {"id": p["id"], **r, "dt": round(dt, 2)})

    with cf.ThreadPoolExecutor(a.workers) as pool:
        for i, _ in enumerate(pool.map(one, todo)):
            if i % 200 == 0:
                print(f"  {i}/{len(todo)}", file=sys.stderr, flush=True)


def cmd_layout(a):
    sys.path.insert(0, os.path.join(os.path.dirname(ROOT), "model_server"))
    from PIL import Image
    from layout import LayoutModel

    model = LayoutModel()
    have = done("layout.jsonl")
    todo = [p for p in pages() if p["id"] not in have]
    print(f"layout: {len(todo)} pages on {model.device}", file=sys.stderr)
    for i, p in enumerate(todo):
        im = Image.open(os.path.join(IMAGES, p["id"] + ".jpg")).convert("RGB")
        regions, ms = model.detect(im)
        append("layout.jsonl", {"id": p["id"], "w": im.width, "h": im.height,
                                "regions": [{"bbox": [round(v, 1) for v in r.bbox], "label": r.label,
                                             "score": round(r.score, 3)} for r in regions]})
        if i % 200 == 0:
            print(f"  {i}/{len(todo)} ({ms:.0f} ms)", file=sys.stderr, flush=True)


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("teacher")
    t.add_argument("--model", default="qwen3.5:4b")
    t.add_argument("--workers", type=int, default=2)
    sub.add_parser("layout")
    a = ap.parse_args()
    {"teacher": cmd_teacher, "layout": cmd_layout}[a.cmd](a)


if __name__ == "__main__":
    main()
