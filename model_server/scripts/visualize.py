"""Post images to a running layout service and draw boxes + reading-order numbers.

usage: python scripts/visualize.py OUT_DIR IMG [IMG ...] [--url http://127.0.0.1:8765]
                                   [--order model|xycut] [--direction auto|ltr|rtl|vertical_rtl]
"""

import argparse
import json
import pathlib
import time

import httpx
from PIL import Image, ImageDraw, ImageFont

COLORS = {
    "text": (30, 120, 255), "vertical_text": (0, 170, 200), "title": (220, 0, 0),
    "heading": (255, 90, 0), "image": (0, 170, 0), "caption": (160, 0, 200),
    "table": (200, 150, 0), "header": (120, 120, 120), "footer": (120, 120, 120),
    "page_number": (90, 90, 90), "seal": (200, 0, 120), "formula": (0, 0, 0),
}


def font(size):
    for p in ("/System/Library/Fonts/Helvetica.ttc", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"):
        try:
            return ImageFont.truetype(p, size)
        except OSError:
            pass
    return ImageFont.load_default()


def draw(img_path, resp, out_path):
    img = Image.open(img_path).convert("RGB")
    d = ImageDraw.Draw(img, "RGBA")
    lw = max(2, img.width // 400)
    f, fs = font(max(16, img.width // 45)), font(max(10, img.width // 90))
    for r in resp["regions"]:
        c = COLORS.get(r["label"], (255, 0, 255))
        x1, y1, x2, y2 = r["bbox"]
        d.rectangle([x1, y1, x2, y2], outline=c + (255,), width=lw, fill=c + (30,))
        tag = str(r["order"])
        tb = d.textbbox((x1, y1), tag, font=f)
        d.rectangle([tb[0] - 3, tb[1] - 3, tb[2] + 3, tb[3] + 3], fill=c + (230,))
        d.text((x1, y1), tag, fill="white", font=f)
        d.text((x1 + 2, y2 - fs.size - 4), f"{r['label']} {r['score']:.2f}", fill=c + (255,), font=fs)
    img.save(out_path, quality=85)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out_dir")
    ap.add_argument("images", nargs="+")
    ap.add_argument("--url", default="http://127.0.0.1:8765")
    ap.add_argument("--order", default="model")
    ap.add_argument("--direction", default="auto")
    a = ap.parse_args()
    out = pathlib.Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    rows = []
    with httpx.Client(timeout=120) as c:
        for p in map(pathlib.Path, a.images):
            t = time.perf_counter()
            with open(p, "rb") as fh:
                r = c.post(f"{a.url}/layout", params={"order": a.order, "direction": a.direction},
                           files={"image": (p.name, fh, "image/jpeg")})
            r.raise_for_status()
            rt = (time.perf_counter() - t) * 1000
            resp = r.json()
            suffix = a.order if a.order == "model" else f"xycut_{resp.get('direction')}"
            draw(p, resp, out / f"{p.stem}__{suffix}.jpg")
            (out / f"{p.stem}__{suffix}.json").write_text(json.dumps(resp, indent=1))
            labels = {}
            for g in resp["regions"]:
                labels[g["label"]] = labels.get(g["label"], 0) + 1
            rows.append((p.name, resp["width"], resp["height"], resp["elapsed_ms"], rt, labels))
            print(f"{p.name:38s} {resp['width']}x{resp['height']:<5} model {resp['elapsed_ms']:7.1f} ms"
                  f"  roundtrip {rt:7.1f} ms  {labels}")


if __name__ == "__main__":
    main()
