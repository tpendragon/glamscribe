#!/usr/bin/env python3
"""Sample pages for the crop-level script classifier (see SCRIPT_MODEL.md).

Pages come from Princeton Digital Collections items whose catalogue languages
all map to one script class. Interior pages only (covers and target cards are
mostly Latin labels), downloaded at !1600,1600 so letters are sharp enough to
tell scripts apart. Eval-set items are excluded; the train/val split is by
item.

Stdlib only, resumable (HTTP cached under data/cache/, images skipped if
present). Run from router/:  python3 -I script_sample.py
Writes data/script/pages.jsonl and data/script/images/.
"""
import concurrent.futures as cf
import hashlib
import json
import math
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import urllib.parse  # noqa: E402

from sample import DATA, cached, eval_ids, fetch, key, log, manifest, search  # noqa: E402

OUT = os.path.join(DATA, "script")
IMAGES = os.path.join(OUT, "images")
SIDE = 1600
SEED = 7

# class -> (catalogue languages, target pages, max pages per item)
CLASSES = {
    "latin": (["English", "Spanish", "French", "Portuguese", "German", "Latin", "Italian",
               "Middle English", "Catalan", "Dutch", "Quechua", "Mayan languages"], 450, 3),
    "cyrillic": (["Russian", "Ukrainian", "Belarusian"], 350, 3),
    "greek": (["Greek, Modern (1453-)", "Ancient Greek", "Greek", "Greek, Ancient (to 1453)"], 600, 4),
    "arabic": (["Arabic", "Urdu", "Persian", "Pushto |  Pashto", "Ottoman Turkish", "Sindhi",
                "Saraiki", "Baluchi", "Turkish, Ottoman (1500-1928)"], 450, 3),
    "hebrew": (["Hebrew", "Yiddish"], 600, 5),
    "han": (["Chinese"], 350, 4),
    "kana": (["Japanese"], 600, 5),
    "hangul": (["Korean"], 150, 8),
    "devanagari": (["Hindi", "Nepali", "Marathi", "Sanskrit"], 300, 4),
    "bengali": (["Bengali", "Assamese"], 250, 4),
    "gurmukhi": (["Panjabi |  Punjabi", "Panjabi"], 250, 3),
    "ethiopic": (["Geez"], 250, 4),
    "other": (["Sinhala", "Telugu", "Tamil", "Gujarati", "Oriya", "Armenian", "Kannada",
               "Burmese", "Malayalam", "Georgian", "Syriac", "Sinhala |  Sinhalese",
               "Dzongkha", "Coptic"], 450, 4),
}
# Figgy's own catalogue has far more CJK items than Digital Collections
# (which lists 9 Chinese items and no Korean ones): candidates come from both.
FIGGY_LANGS = {"han": ["Chinese"], "kana": ["Japanese"], "hangul": ["Korean"],
               # manuscripts and early printing, scarce in Digital Collections
               "hebrew": ["Hebrew", "Yiddish"], "greek": ["Greek, Ancient (to 1453)"],
               "arabic": ["Turkish, Ottoman (1500-1928)"], "ethiopic": ["Geez"],
               "other": ["Coptic", "Armenian", "Syriac", "Georgian", "Tamil", "Telugu"]}
FIGGY_CATALOG = "https://figgy.princeton.edu/catalog.json"
LANG_CLASS = {l: c for c, (ls, _, _) in CLASSES.items() for l in ls}
NEUTRAL = {"No linguistic content", "No linguistic content; Not applicable"}


def split_of(item_id):
    return "val" if int(hashlib.sha1(item_id.encode()).hexdigest(), 16) % 10 == 0 else "train"


def items_for(lang, want):
    first = search([("language", lang)])
    n_pages = max(1, math.ceil(first["count"] / 50))
    rng = random.Random(f"{SEED}:{lang}")
    order = list(range(1, n_pages + 1))
    rng.shuffle(order)
    ids = []
    for p in order:
        ids += search([("language", lang)], p)["ids"]
        if len(ids) >= want:
            break
    return list(dict.fromkeys(ids))


def figgy_items(lang, want):
    """Open Figgy items whose catalogue language facet includes `lang`."""
    def page(n):
        qs = urllib.parse.urlencode([("f[display_language_ssim][]", lang), ("f[visibility_ssim][]", "open"),
                                     ("per_page", "100"), ("page", str(n))])
        return cached("figgy_" + key(qs) + ".json", lambda: json.loads(fetch(FIGGY_CATALOG + "?" + qs)))

    first = page(1)
    order = list(range(1, first["meta"]["pages"]["total_pages"] + 1))
    random.Random(f"{SEED}:figgy:{lang}").shuffle(order)
    ids = []
    for n in order:
        ids += [d["id"] for d in page(n)["data"] if d.get("type") in ("Scanned Resource", "Ephemera Folder")]
        if len(ids) >= want:
            break
    return list(dict.fromkeys(ids))


def interior(uuid, n, k):
    """k distinct interior canvases: skip the first 8% and last 5% (covers, plates)."""
    lo, hi = min(n - 1, max(1, int(n * 0.08))), max(1, int(n * 0.95))
    pool = list(range(lo, hi)) or list(range(n))
    rng = random.Random(f"{SEED}:{uuid}")
    return sorted(rng.sample(pool, min(k, len(pool))))


def main():
    os.makedirs(IMAGES, exist_ok=True)
    skip = eval_ids()
    pages, taken = [], set()
    for cls, (langs, target, per_item) in CLASSES.items():
        want_items = math.ceil(target / per_item) * 2  # some items drop (mixed langs, no canvases)
        per_lang = max(10, math.ceil(want_items / len(langs)))
        cands = []
        for lang in langs:
            cands += [(lang, i) for i in items_for(lang, per_lang * 2)[: per_lang * 2]]
        for lang in FIGGY_LANGS.get(cls, []):
            cands += [(lang, i) for i in figgy_items(lang, want_items * 2)]
        random.Random(f"{SEED}:{cls}").shuffle(cands)
        got = 0
        with cf.ThreadPoolExecutor(6) as pool:
            mans = pool.map(lambda c: (c, manifest(c[1])), [c for c in cands if c[1] not in skip])
            for (lang, uuid), m in mans:
                if got >= target or uuid in taken or not m["canvases"]:
                    continue
                item_langs = set(m["metadata"].get("Language", [])) - NEUTRAL
                if not item_langs or {LANG_CLASS.get(l) for l in item_langs} != {cls}:
                    continue  # mixed-script or unmapped catalogue languages
                taken.add(uuid)
                n = len(m["canvases"])
                for idx in interior(uuid, n, min(per_item, target - got)):
                    c = m["canvases"][idx]
                    pages.append({"id": f"{uuid}_{idx:04d}", "item_id": uuid, "canvas_index": idx,
                                  "num_canvases": n, "image_service": c["service"],
                                  "languages": sorted(item_langs), "label": cls,
                                  "split": split_of(uuid), "item_label": m["label"][:120]})
                    got += 1
        log(f"{cls}: {got} pages from {len({p['item_id'] for p in pages if p['label'] == cls})} items")

    def download(p):
        path = os.path.join(IMAGES, p["id"] + ".jpg")
        if os.path.exists(path):
            return True
        try:
            b = fetch(p["image_service"] + f"/full/!{SIDE},{SIDE}/0/default.jpg", binary=True)
        except Exception as e:  # noqa: BLE001
            log(f"  skip {p['id']}: {e}")
            return False
        with open(path + ".tmp", "wb") as f:
            f.write(b)
        os.replace(path + ".tmp", path)
        return True

    with cf.ThreadPoolExecutor(6) as pool:
        ok = list(pool.map(download, pages))
    pages = [p for p, k in zip(pages, ok) if k]
    with open(os.path.join(OUT, "pages.jsonl"), "w") as f:
        for p in pages:
            f.write(json.dumps(p, ensure_ascii=False) + "\n")
    log(f"wrote {len(pages)} pages")


if __name__ == "__main__":
    main()
