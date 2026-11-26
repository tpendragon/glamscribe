#!/usr/bin/env python3
"""Send one OCR request per image to an mlx_vlm.server (OpenAI-compatible) and save the output.

Stdlib only. Example:
  python scripts/ocr_request.py --model mlx-community/dots.mocr-8bit \
      --prompt-file prompts/dots_mocr_layout_all_en.txt --out out/dots_layout \
      ../evals/images/en_typescript__e7b4db01_001.jpg
"""

import argparse
import base64
import json
import mimetypes
import pathlib
import sys
import time
import urllib.request


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("images", nargs="+")
    ap.add_argument("--model", required=True)
    ap.add_argument("--prompt-file", required=True)
    ap.add_argument("--out", required=True, help="output directory")
    ap.add_argument("--url", default="http://127.0.0.1:8080/v1/chat/completions")
    ap.add_argument("--max-tokens", type=int, default=4096)
    ap.add_argument("--max-pixels", type=int, default=None)
    ap.add_argument("--min-pixels", type=int, default=None)
    ap.add_argument("--repetition-penalty", type=float, default=None)
    ap.add_argument("--repetition-context-size", type=int, default=None)
    ap.add_argument("--top-k", type=int, default=None)
    ap.add_argument("--enable-thinking", choices=["true", "false"], default=None)
    args = ap.parse_args()

    prompt = pathlib.Path(args.prompt_file).read_text()
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    results = []
    for img in args.images:
        p = pathlib.Path(img)
        mime = mimetypes.guess_type(p.name)[0] or "image/jpeg"
        data_url = f"data:{mime};base64," + base64.b64encode(p.read_bytes()).decode()
        content = [{"type": "image_url", "image_url": {"url": data_url}}]
        if prompt:  # an empty prompt file means "image only" (LightOnOCR transcription mode)
            content.append({"type": "text", "text": prompt})
        body = {
            "model": args.model,
            "messages": [{"role": "user", "content": content}],
            "temperature": 0,
            "max_tokens": args.max_tokens,
            "stream": False,
        }
        for k in ("max_pixels", "min_pixels", "repetition_penalty", "repetition_context_size", "top_k"):
            if getattr(args, k) is not None:
                body[k] = getattr(args, k)
        if args.enable_thinking is not None:
            body["enable_thinking"] = args.enable_thinking == "true"
        req = urllib.request.Request(
            args.url,
            data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"},
        )
        t0 = time.time()
        try:
            with urllib.request.urlopen(req, timeout=1800) as r:
                resp = json.load(r)
        except urllib.error.HTTPError as e:
            print(f"{p.name}: HTTP {e.code} {e.read()[:500]!r}", file=sys.stderr)
            continue
        dt = time.time() - t0
        text = resp["choices"][0]["message"]["content"] or ""
        usage = resp.get("usage", {})
        (out / f"{p.stem}.txt").write_text(text)
        (out / f"{p.stem}.json").write_text(json.dumps(resp, ensure_ascii=False, indent=1))
        row = {
            "image": p.name,
            "seconds": round(dt, 1),
            "prompt_tokens": usage.get("prompt_tokens"),
            "completion_tokens": usage.get("completion_tokens"),
            "finish_reason": resp["choices"][0].get("finish_reason"),
        }
        results.append(row)
        print(json.dumps(row), flush=True)
    (out / "_timings.json").write_text(json.dumps(results, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
