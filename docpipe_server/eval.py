"""Evaluate docpipe pipelines on evals/images vs evals/ground_truth (stdlib only).

CER = Levenshtein / len(ref) on normalized text (same normalization as
lib/ocr_runner/metrics.ex; whitespace removed entirely for ja_*). bow_f1 is order-insensitive:
high bow_f1 with high CER points at reading-order problems.

Usage: python eval.py OUT_DIR model[=url] ...
  e.g. python eval.py eval_out mineru-vlm docling-standard docling-granite
"""

import base64
import collections
import glob
import json
import os
import re
import sys
import time
import unicodedata
import urllib.request

ROOT = "/Users/tpendragon/Projects/ocr_runner/evals"
URLS = {"mineru-vlm": "http://127.0.0.1:8772", "docling-standard": "http://127.0.0.1:8773",
        "docling-granite": "http://127.0.0.1:8773"}


def normalize(t: str) -> str:
    t = unicodedata.normalize("NFC", t)
    t = re.sub(r"<[^>]+>", " ", t)
    t = re.sub(r"(?m)^\s{0,3}#+\s*", "", t)
    t = re.sub(r"\*\*|__|`", "", t)
    t = re.sub(r"(?m)^\s*[-*]\s+", "", t)
    t = t.replace("[?]", "")
    t = re.sub(r"[“”„«»]", '"', t)
    t = re.sub(r"[‘’‚]", "'", t)
    t = re.sub(r"[–—]", "-", t)
    return re.sub(r"\s+", " ", t).strip()


def lev(a, b) -> int:
    if len(a) < len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


def bow_f1(h: str, r: str) -> float:
    strip = lambda s: collections.Counter(w for w in (re.sub(r"[^\w]", "", x) for x in s.split()) if w)
    hc, rc = strip(h), strip(r)
    ov = sum((hc & rc).values())
    if not hc or not rc:
        return 0.0
    p, rr = ov / sum(hc.values()), ov / sum(rc.values())
    return 0.0 if ov == 0 else 2 * p * rr / (p + rr)


def score(pid: str, hyp: str, ref: str) -> dict:
    h, r = normalize(hyp), normalize(ref)
    f1 = bow_f1(h, r)
    if pid.startswith("ja_"):
        h, r = re.sub(r"\s+", "", h), re.sub(r"\s+", "", r)
        f1 = None
    cer = (0.0 if not h else 1.0) if not r else lev(h, r) / len(r)
    return {"cer": round(cer, 4), "bow_f1": None if f1 is None else round(f1, 4), "ref_chars": len(r), "hyp_chars": len(h)}


def call(url: str, model: str, path: str) -> dict:
    b64 = base64.b64encode(open(path, "rb").read()).decode()
    body = {"model": model, "messages": [{"role": "user", "content": [
        {"type": "text", "text": "OCR this page."},
        {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}}]}]}
    req = urllib.request.Request(url + "/v1/chat/completions", json.dumps(body).encode(),
                                 {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=1800) as resp:
        return json.load(resp)


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    for spec in sys.argv[2:]:
        model, _, url = spec.partition("=")
        url = url or URLS[model]
        rows = []
        for img in sorted(glob.glob(f"{ROOT}/images/*.jpg")):
            pid = os.path.basename(img)[:-4]
            ref = open(f"{ROOT}/ground_truth/{pid}.md").read()
            t0 = time.time()
            try:
                resp = call(url, model, img)
                hyp = resp["choices"][0]["message"]["content"]
                nblocks = len(resp.get("blocks", []))
                nbbox = sum(1 for b in resp.get("blocks", []) if b.get("bbox"))
            except Exception as e:  # noqa: BLE001
                hyp, nblocks, nbbox = "", 0, 0
                print("ERR", model, pid, e, file=sys.stderr)
            dt = time.time() - t0
            s = score(pid, hyp, ref) | {"id": pid, "model": model, "seconds": round(dt, 2),
                                         "blocks": nblocks, "blocks_with_bbox": nbbox}
            rows.append(s)
            open(f"{out}/{model}__{pid}.txt", "w").write(hyp)
            print(json.dumps(s), flush=True)
        with open(f"{out}/{model}.jsonl", "w") as f:
            f.writelines(json.dumps(r) + "\n" for r in rows)


if __name__ == "__main__":
    main()
