"""Page-level script + orientation from the crop classifier (see SCRIPT_MODEL.md).

The crop model sees 224 px windows. A page is resized so its long side is
1600 px (fine scale) and 800 px (coarse scale, for big display type), tiled
into windows, and the per-window predictions are voted:

- a window counts as text when 1 - p(none) >= TEXT_MIN;
- fewer than MIN_TEXT_WINDOWS text windows -> no text;
- script share = text-weighted mean of the per-window script distribution
  (none removed); every script with share >= SHARE_MIN is reported;
- orientation = argmax of the summed log-probabilities over text windows;
  rotate only when >= ROTATE_VOTES of the text windows vote for it (the summed
  probability saturates and is not a usable confidence). Unlike the page
  classifier, this is reliable on Hebrew (held-out upright pages: 389/390 kept).

This module is numpy/PIL only; `run` is any callable mapping a uint8
(N,224,224,3) batch to (script_probs (N,C), orient_probs (N,4)).
"""
import numpy as np
from PIL import Image

CLASSES = ["latin", "cyrillic", "arabic", "han", "kana", "hangul", "greek", "hebrew",
           "devanagari", "bengali", "gurmukhi", "ethiopic", "other", "none"]
NONE = CLASSES.index("none")
ORIENT = [0, 90, 180, 270]
WIN = 224
SCALES = (1600, 800)
TEXT_MIN = 0.7
MIN_TEXT_WINDOWS = 4
SHARE_MIN = 0.35
# rotate only when this share of the (text-weighted) windows vote for the orientation
ROTATE_VOTES = 0.8
PAD = (255, 255, 255)


def tiles(n, win=WIN):
    """Window offsets covering [0, n): stride = win, last window flush with the edge."""
    if n <= win:
        return [0]
    k = -(-n // win)
    return [int(np.floor(i * (n - win) / (k - 1) + 0.5)) for i in range(k)]  # half up, as in Elixir


def windows(img: Image.Image, scales=SCALES):
    img = img.convert("RGB")
    out = []
    for side in scales:
        s = side / max(img.size)
        im = img.resize((max(1, round(img.width * s)), max(1, round(img.height * s))), Image.BILINEAR)
        if im.width < WIN or im.height < WIN:  # pad tiny pages onto white
            c = Image.new("RGB", (max(WIN, im.width), max(WIN, im.height)), PAD)
            c.paste(im, (0, 0))
            im = c
        a = np.asarray(im)
        for y in tiles(im.height):
            for x in tiles(im.width):
                out.append(a[y:y + WIN, x:x + WIN])
    return np.stack(out)


def aggregate(sp, op, text_min=TEXT_MIN, share_min=SHARE_MIN, min_windows=MIN_TEXT_WINDOWS):
    sp, op = np.asarray(sp, np.float64), np.asarray(op, np.float64)
    text = 1.0 - sp[:, NONE]
    keep = text >= text_min
    res = {"text_windows": int(keep.sum()), "windows": len(sp)}
    if keep.sum() < min_windows:
        return {**res, "has_text": False, "scripts": ["none"], "shares": {}, "orientation": 0,
                "orientation_p": 0.0, "orientation_votes": 0.0, "rotate": 0}
    w = text[keep]
    p = sp[keep].copy()
    p[:, NONE] = 0
    p /= p.sum(1, keepdims=True)
    share = (w[:, None] * p).sum(0) / w.sum()
    order = np.argsort(-share)
    scripts = [CLASSES[i] for i in order if i != NONE and share[i] >= share_min] or [CLASSES[order[0]]]
    lo = (w[:, None] * np.log(op[keep] + 1e-6)).sum(0)
    po = np.exp(lo - lo.max())
    po /= po.sum()
    k = int(po.argmax())
    votes = float((w * (op[keep].argmax(1) == k)).sum() / w.sum())
    rotate = ORIENT[k] if ORIENT[k] != 0 and votes >= ROTATE_VOTES else 0
    return {**res, "has_text": True, "scripts": scripts,
            "shares": {CLASSES[i]: round(float(share[i]), 3) for i in order[:4] if share[i] >= 0.02},
            "orientation": ORIENT[k], "orientation_p": round(float(po.max()), 3),
            "orientation_votes": round(votes, 3), "rotate": rotate}


def to_router_scripts(scripts):
    """Crop class 'kana' means Japanese text, which the router calls han + kana."""
    out = []
    for s in scripts:
        out += ["han", "kana"] if s == "kana" else [s]
    return list(dict.fromkeys(out))


def predict(img, run, **kw):
    sp, op = run(windows(img))
    r = aggregate(sp, op, **kw)
    r["router_scripts"] = to_router_scripts(r["scripts"])
    return r
