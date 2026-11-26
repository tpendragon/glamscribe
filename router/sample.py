#!/usr/bin/env python3
"""Build a stratified sample of page images from Princeton Digital Collections
for training a page-type router classifier.

Stdlib only. Run from anywhere:  python3 -I router/sample.py [--total 2000]

Phases (all resumable; HTTP responses are cached under data/cache/):
  1. count   - query search result counts for every stratification cell
  2. alloc   - sqrt-proportional page allocation per cell (min 10, cap)
  3. items   - pick random search result pages per cell, collect item uuids
               (excluding eval-set manifests and items already taken by
               another cell)
  4. pages   - fetch manifests, choose canvases (1 random interior page +
               the first page with p=0.5), seeded per item
  5. images  - download {service}/full/!512,512/0/default.jpg
  6. write data/pages.jsonl + print stats
"""
import argparse
import collections
import concurrent.futures as cf
import glob
import hashlib
import html
import json
import math
import os
import random
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(ROOT)
DATA = os.path.join(ROOT, "data")
IMAGES = os.path.join(DATA, "images")
CACHE = os.path.join(DATA, "cache")
SEARCH = "https://digital-collections.princeton.edu/search"
FIGGY = "https://figgy.princeton.edu/concern"
SEED = 42
UA = "ocr-router-sampler/0.1 (research; polite)"
MAX_WORKERS = 6

N_FORMATS = 14
N_LANGS = 20
# Collections sampled as their own cells (regardless of format/language).
COLLECTIONS = [
    "Medieval and Renaissance Mediterranean Manuscripts",
    "Manuscripts of the Islamic World",
    "Yemeni Manuscript Digitization Initiative",
    "Princeton’s Holdings of the al-Madani Library",
    "Ethiopic Manuscripts",
    "Mesoamerican Manuscripts",
    "Princeton Slavic Collections",
    "The Art of Japanese Publishing",
    "In Principio: Europe's First Printers, 1450-1470",
    "The Sid Lapidus '59 Collection on Liberty and the American Revolution",
    "Comic Art Collections",
    "Alchemy and the Ripley Scrolls 1400-1700",
    "Jewish Underground Ephemera from Late British Mandate Palestine",
    "Industrial Relations Ephemera",
]
# Per-cell minimum page allocations (overrides the default min).
MIN_PAGES = {"coll:Industrial Relations Ephemera": 60}
# Extra language-only cells for scripts not covered by top-20 languages.
EXTRA_LANGS = ["Chinese", "Japanese", "Geez", "Sinhala", "Nepali", "Telugu",
               "Tamil", "Ottoman Turkish", "Italian"]

_lock = threading.Lock()


def log(*a):
    with _lock:
        print(*a, file=sys.stderr, flush=True)


# ---------------------------------------------------------------- http
def fetch(url, binary=False, retries=5, allow_404=False):
    delay = 1.0
    for attempt in range(retries):
        time.sleep(0.15 + random.random() * 0.2)  # politeness
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=60) as r:
                body = r.read()
                return body if binary else body.decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            if e.code == 404 and allow_404:
                return None
            if e.code < 500 and e.code != 429:
                raise
            log(f"  HTTP {e.code} {url} (attempt {attempt + 1})")
        except Exception as e:  # URLError, timeouts, resets
            log(f"  ERR {type(e).__name__} {url} (attempt {attempt + 1})")
        time.sleep(delay)
        delay *= 2
    raise RuntimeError(f"giving up on {url}")


def cached(name, producer):
    path = os.path.join(CACHE, name)
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    val = producer()
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(val, f, ensure_ascii=False)
    os.replace(tmp, path)
    return val


def key(s):
    return hashlib.sha1(s.encode()).hexdigest()[:16]


# ---------------------------------------------------------------- search
ITEM_RE = re.compile(r'href="/i/[^"]*/item/([0-9a-f-]{36})"')
COUNT_RE = re.compile(r"([0-9,]+) Results")


def search_url(filters, page=1, per_page=50):
    qs = [("q", "")] + [(f"filter[{k}][]", v) for k, v in filters] + [
        ("per_page", str(per_page)), ("page", str(page))]
    return SEARCH + "?" + urllib.parse.urlencode(qs)


def search(filters, page=1, per_page=50):
    url = search_url(filters, page, per_page)

    def prod():
        body = fetch(url)
        m = COUNT_RE.search(body)
        count = int(m.group(1).replace(",", "")) if m else 0
        ids = list(dict.fromkeys(ITEM_RE.findall(body)))
        if not ids:
            count = 0
        return {"count": count, "ids": ids}
    return cached("search_" + key(url) + ".json", prod)


# ---------------------------------------------------------------- manifest
def _vals(v):
    out = []
    for x in v if isinstance(v, list) else [v]:
        if isinstance(x, dict):
            x = x.get("@value") or x.get("label") or ""
        if isinstance(x, str):
            x = html.unescape(re.sub(r"<[^>]+>", "", x)).strip()
            if x:
                out.append(x)
    return out


def manifest(uuid):
    def prod():
        for kind in ("scanned_resources", "ephemera_folders"):
            url = f"{FIGGY}/{kind}/{uuid}/manifest"
            body = fetch(url, allow_404=True)
            if body is None:
                continue
            d = json.loads(body)
            md = {}
            for e in d.get("metadata", []) or []:
                lab = e.get("label")
                if isinstance(lab, list):
                    lab = lab[0] if lab else ""
                if lab in ("Language", "Format", "Content Type", "Type",
                           "Member Of Collections", "Genre", "Date"):
                    md[lab] = _vals(e.get("value"))
            label = _vals(d.get("label"))
            canvases = []
            seqs = d.get("sequences") or []
            for c in (seqs[0].get("canvases", []) if seqs else []):
                try:
                    res = c["images"][0]["resource"]
                    svc = res["service"]["@id"]
                except (KeyError, IndexError, TypeError):
                    continue
                canvases.append({
                    "label": " ".join(_vals(c.get("label"))),
                    "service": svc,
                    "width": c.get("width") or res.get("width"),
                    "height": c.get("height") or res.get("height"),
                })
            return {"manifest_url": url, "label": label[0] if label else "",
                    "metadata": md, "canvases": canvases}
        return {"manifest_url": None, "canvases": []}
    return cached("manifest_" + uuid + ".json", prod)


# ---------------------------------------------------------------- cells
def build_cells():
    facets = json.load(open(os.path.join(REPO, "evals", "collection_facets.json")))
    fmts = [f["value"] for f in facets["format"][:N_FORMATS]]
    langs = [l["value"] for l in facets["language"][:N_LANGS]]
    cells = []
    for c in COLLECTIONS:
        cells.append({"cell": f"coll:{c}", "filters": [("collection", c)]})
    for f in fmts:
        for l in langs:
            cells.append({"cell": f"fmt:{f}|lang:{l}",
                          "filters": [("format", f), ("language", l)]})
    for l in EXTRA_LANGS:
        if l not in langs:
            cells.append({"cell": f"lang:{l}", "filters": [("language", l)]})
    return cells


def allocate(cells, total, min_pages=10, cap_frac=0.04):
    """sqrt-proportional allocation; each cell gets >= min(min_pages, avail)
    and <= cap. avail ~ 1.5 pages per item."""
    cap = max(min_pages, int(total * cap_frac))
    live = [c for c in cells if c["count"] > 0]
    for c in live:
        c["avail"] = int(c["count"] * 1.5)
    alloc = {}
    fixed = {}
    for _ in range(50):
        rest = [c for c in live if c["cell"] not in fixed]
        budget = total - sum(fixed.values())
        w = {c["cell"]: math.sqrt(c["count"]) for c in rest}
        sw = sum(w.values()) or 1
        changed = False
        for c in rest:
            a = budget * w[c["cell"]] / sw
            lo = min(MIN_PAGES.get(c["cell"], min_pages), c["avail"])
            hi = min(max(cap, lo), c["avail"])
            if a < lo or a > hi:
                fixed[c["cell"]] = lo if a < lo else hi
                changed = True
            else:
                alloc[c["cell"]] = a
        if not changed:
            break
    alloc.update(fixed)
    for c in live:
        c["alloc"] = max(1, round(alloc[c["cell"]]))
    return live


# ---------------------------------------------------------------- main
def eval_ids():
    ids = set()
    for p in glob.glob(os.path.join(REPO, "evals", "pages*.json")):
        for e in json.load(open(p)):
            if e.get("manifest_id"):
                ids.add(e["manifest_id"])
    return ids


def choose_canvases(uuid, n):
    rng = random.Random(f"{SEED}:{uuid}")
    if n == 0:
        return []
    if n == 1:
        return [0]
    picks = [rng.randrange(1, n)]  # interior / non-first page
    if rng.random() < 0.5:
        picks.insert(0, 0)
    return picks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--total", type=int, default=2000)
    args = ap.parse_args()
    os.makedirs(IMAGES, exist_ok=True)
    os.makedirs(CACHE, exist_ok=True)
    pool = cf.ThreadPoolExecutor(MAX_WORKERS)

    # 1. counts
    cells = build_cells()
    log(f"[count] {len(cells)} cells")
    for c, r in zip(cells, pool.map(lambda c: search(c["filters"]), cells)):
        c["count"] = r["count"]
    live = allocate(cells, args.total)
    log(f"[alloc] {len(live)} non-empty cells, "
        f"{sum(c['alloc'] for c in live)} pages planned")

    # 2. items per cell: random result pages
    excluded = eval_ids()
    seen = set(excluded)
    plan = []  # (cell, uuid)
    # rarest cells first so specific cells claim shared items
    for c in sorted(live, key=lambda c: c["count"]):
        rng = random.Random(f"{SEED}:{c['cell']}")
        need_items = math.ceil(c["alloc"] / 1.5) + 2
        npages = max(1, math.ceil(c["count"] / 50))
        order = list(range(1, npages + 1))
        rng.shuffle(order)
        want_pages = order[:max(1, math.ceil(need_items * 1.5 / 50))]
        cand = []
        for r in pool.map(lambda p: search(c["filters"], p), want_pages):
            cand.extend(r["ids"])
        rng.shuffle(cand)
        c["items"] = [u for u in cand if u not in seen][:need_items]
        seen.update(c["items"])
    log(f"[items] {sum(len(c['items']) for c in live)} items "
        f"({len(excluded)} eval manifests excluded)")

    # 3. manifests + canvas choice, stop each cell when alloc reached
    todo = [(c, u) for c in live for u in c["items"]]
    mans = {}
    done = 0
    for (c, u), m in zip(todo, pool.map(lambda t: manifest(t[1]), todo)):
        mans[u] = m
        done += 1
        if done % 100 == 0:
            log(f"  manifests {done}/{len(todo)}")
    pages = []
    for c in live:
        got = 0
        for u in c["items"]:
            if got >= c["alloc"]:
                break
            m = mans[u]
            n = len(m["canvases"])
            for i in choose_canvases(u, n)[: c["alloc"] - got]:
                cv = m["canvases"][i]
                md = m["metadata"]
                pages.append({
                    "id": f"{u}_{i:04d}",
                    "item_id": u,
                    "manifest_url": m["manifest_url"],
                    "canvas_index": i,
                    "num_canvases": n,
                    "canvas_label": cv["label"],
                    "image_service": cv["service"],
                    "width": cv["width"],
                    "height": cv["height"],
                    "item_label": m["label"],
                    "languages": md.get("Language", []),
                    "formats": (md.get("Format", []) or md.get("Content Type", [])
                                or md.get("Genre", [])),
                    "types": md.get("Type", []),
                    "genres": md.get("Genre", []),
                    "collections": md.get("Member Of Collections", []),
                    "date": md.get("Date", []),
                    "cell": c["cell"],
                    "image": f"data/images/{u}_{i:04d}.jpg",
                })
                got += 1
    log(f"[pages] {len(pages)} pages selected")

    # 4. images
    def dl(p):
        path = os.path.join(ROOT, p["image"])
        if os.path.exists(path) and os.path.getsize(path) > 0:
            return True
        try:
            b = fetch(p["image_service"] + "/full/!512,512/0/default.jpg",
                      binary=True)
        except Exception as e:
            log(f"  image failed {p['id']}: {e}")
            return False
        with open(path + ".tmp", "wb") as f:
            f.write(b)
        os.replace(path + ".tmp", path)
        return True
    ok = []
    for i, (p, r) in enumerate(zip(pages, pool.map(dl, pages))):
        if r:
            ok.append(p)
        if (i + 1) % 200 == 0:
            log(f"  images {i + 1}/{len(pages)}")

    # 5. write
    with open(os.path.join(DATA, "pages.jsonl"), "w") as f:
        for p in ok:
            f.write(json.dumps(p, ensure_ascii=False) + "\n")
    with open(os.path.join(DATA, "cells.json"), "w") as f:
        json.dump([{k: c[k] for k in ("cell", "count", "alloc")} |
                   {"pages": sum(1 for p in ok if p["cell"] == c["cell"])}
                   for c in live], f, ensure_ascii=False, indent=1)
    keep = {os.path.basename(p["image"]) for p in ok}
    for fn in os.listdir(IMAGES):
        if fn.endswith(".jpg") and fn not in keep:
            os.remove(os.path.join(IMAGES, fn))
    stats(ok)


def stats(pages):
    def show(title, counter, n=40):
        print(f"\n== {title} ==")
        for k, v in counter.most_common(n):
            print(f"{v:5d}  {k}")
    print(f"total pages: {len(pages)}  items: {len({p['item_id'] for p in pages})}")
    mb = sum(os.path.getsize(os.path.join(ROOT, p["image"])) for p in pages) / 1e6
    print(f"total image MB: {mb:.1f}")
    show("format (manifest)", collections.Counter(
        f for p in pages for f in (p["formats"] or ["?"])))
    show("language (manifest)", collections.Counter(
        l for p in pages for l in (p["languages"] or ["?"])))
    show("cell", collections.Counter(p["cell"] for p in pages), 400)


if __name__ == "__main__":
    main()
