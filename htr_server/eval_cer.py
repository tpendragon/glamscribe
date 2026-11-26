"""CER of the running HTR server on evals/images/med_*.jpg vs both ground-truth variants.

usage: python eval_cer.py [MODEL ...]      (default: kraken:catmus-medieval)
       env HTR_URL (default http://127.0.0.1:8774/v1/chat/completions), EVAL_GLOB (default med_*.jpg)

GT: evals/ground_truth/<id>.md (abbreviations expanded) and <id>.diplomatic.md (unexpanded).
CER = Levenshtein / len(GT) after NFC + whitespace normalisation. A second "loose" score also
folds case, u/v, i/j, long s, punctuation, and combining-mark variants (tilde vs macron, etc.).
Per-page results -> results_<model>.jsonl next to this script.
"""

from __future__ import annotations

import base64
import json
import os
import re
import sys
import time
import unicodedata
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "evals"
URL = os.environ.get("HTR_URL", "http://127.0.0.1:8774/v1/chat/completions")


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


def norm(s: str) -> str:
    s = re.sub(r"[#*_>`|]", " ", s).replace("[?]", "")
    s = unicodedata.normalize("NFC", s)
    return re.sub(r"\s+", " ", s).strip()


_ABBR_MARKS = {"̃": "̄", "̅": "̄", "̾": "̄", "ͮ": "̄"}  # tilde/overline/vertical tilde -> macron


def loose(s: str) -> str:
    s = unicodedata.normalize("NFD", norm(s)).lower()
    s = "".join(_ABBR_MARKS.get(c, c) for c in s)
    s = s.replace("ſ", "s").replace("v", "u").replace("j", "i").replace("&", "⁊")
    s = re.sub(r"[.,:;·!?¶\-–—'\"()\[\]/]", "", s)
    return re.sub(r"\s+", " ", unicodedata.normalize("NFC", s)).strip()


def cer(hyp: str, ref: str, f) -> float | None:
    r = f(ref)
    return round(lev(f(hyp), r) / max(1, len(r)), 4) if r else None


def main() -> None:
    models = sys.argv[1:] or ["kraken:catmus-medieval"]
    pattern = os.environ.get("EVAL_GLOB", "med_*.jpg")
    for model in models:
        out = Path(__file__).parent / f"results_{re.sub(r'[^A-Za-z0-9.-]+', '_', model)}.jsonl"
        with out.open("w") as fh:
            for img in sorted((ROOT / "images").glob(pattern)):
                pid = img.stem
                b64 = base64.b64encode(img.read_bytes()).decode()
                body = {"model": model, "messages": [{"role": "user", "content": [
                    {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}},
                    {"type": "text", "text": "Transcribe."}]}]}
                t = time.perf_counter()
                req = urllib.request.Request(URL, json.dumps(body).encode(), {"Content-Type": "application/json"})
                resp = json.load(urllib.request.urlopen(req, timeout=600))
                dt = time.perf_counter() - t
                hyp = resp["choices"][0]["message"]["content"]
                row = {"id": pid, "model": model, "seconds": round(dt, 2), "n_lines": len(resp.get("lines", []))}
                for tag, suffix in (("expanded", ".md"), ("diplomatic", ".diplomatic.md")):
                    gt = ROOT / "ground_truth" / f"{pid}{suffix}"
                    if gt.exists():
                        ref = gt.read_text()
                        row[f"cer_{tag}"] = cer(hyp, ref, norm)
                        row[f"cer_{tag}_loose"] = cer(hyp, ref, loose)
                row["text"] = hyp
                fh.write(json.dumps(row, ensure_ascii=False) + "\n")
                print({k: v for k, v in row.items() if k != "text"}, flush=True)


if __name__ == "__main__":
    main()
