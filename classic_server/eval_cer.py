"""Quick CER/speed eval of the running classic OCR server against evals/ground_truth.

usage: python eval_cer.py ENGINE [ENGINE...]   (ENGINE in tesseract, ppocrv6, rapidocr, applevision)
Writes per-page results as JSON lines to stdout-adjacent file results_<engine>.jsonl.
"""

from __future__ import annotations

import base64
import json
import re
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "evals"
URL = "http://127.0.0.1:8771/v1/chat/completions"

LANG = {  # category prefix -> per-engine language key
    "ar": {"tesseract": "ara", "default": "ar"},
    "en": {"tesseract": "eng", "default": "en"},
    "es": {"tesseract": "spa+eng", "default": "es"},
    "ja": {"tesseract": "jpn_vert+jpn", "default": "japan"},
    "ru": {"tesseract": "rus", "default": "ru"},
    "ur": {"tesseract": "urd", "default": "ur"},
    "visual": {"tesseract": "eng", "default": "en"},
}


def lev(a: str, b: str) -> int:
    if len(a) < len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


def norm(s: str, ja: bool) -> str:
    s = re.sub(r"[#*_>`|]", " ", s)  # strip markdown markup from GT
    s = s.replace("[?]", "")
    return re.sub(r"\s+", "" if ja else " ", s).strip()


def main() -> None:
    for engine in sys.argv[1:]:
        out = Path(__file__).parent / f"results_{engine.replace(':', '_')}.jsonl"
        with out.open("w") as fh:
            for img in sorted((ROOT / "images").glob("*.jpg")):
                pid = img.stem
                cat = pid.split("__")[0]
                lang_cat = cat.split("_")[0]
                gt_path = ROOT / "ground_truth" / f"{pid}.md"
                if not gt_path.exists() or lang_cat not in LANG:
                    continue
                eng, _, opt = engine.partition(":")
                lang = LANG[lang_cat].get(eng, LANG[lang_cat]["default"])
                model = f"{eng}:{lang}" + (f":{opt}" if opt else "")
                b64 = base64.b64encode(img.read_bytes()).decode()
                body = {"model": model, "messages": [{"role": "user", "content": [
                    {"type": "text", "text": "OCR"},
                    {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}}]}]}
                req = urllib.request.Request(URL, json.dumps(body).encode(), {"Content-Type": "application/json"})
                t = time.time()
                try:
                    resp = json.load(urllib.request.urlopen(req, timeout=900))
                    text = resp["choices"][0]["message"]["content"]
                except Exception as e:  # noqa: BLE001
                    text = ""
                    print(pid, "ERROR", e, file=sys.stderr)
                dt = time.time() - t
                ja = lang_cat == "ja"
                g, h = norm(gt_path.read_text(), ja), norm(text, ja)
                cer = lev(h, g) / max(1, len(g))
                rec = {"engine": engine, "model": model, "page": pid, "cat": cat, "cer": round(cer, 4), "sec": round(dt, 2)}
                print(json.dumps(rec), flush=True)
                fh.write(json.dumps(rec) + "\n")


if __name__ == "__main__":
    main()
