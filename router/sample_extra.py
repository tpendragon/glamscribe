#!/usr/bin/env python3
"""Add pages from any IIIF manifests to data/pages.jsonl, for `label.py label`.

The first sample (sample.py) came from Princeton Digital Collections, where
printed books are mostly flat, cropped scans and manuscripts are photographed
as bound codices, so the material head learned "page edges and a binding in
shot" as "manuscript_premodern" (a printed book photographed open: every
verso routed as a manuscript). This adds photographed printed books (and
more manuscripts, so edges alone mean nothing) from other libraries.

Usage (from router/):
  .venv/bin/python sample_extra.py manifests FILE --source NAME [--per 6]
      FILE: one manifest URL per line (# comments ok)
  .venv/bin/python sample_extra.py archive --n 120 [--per 3]
      random pre-1900 Internet Archive texts scanned by libraries (not Google)
      [--query "collection:sifieldbooks" --source ia_sifieldbooks]: any other search instead
  .venv/bin/python sample_extra.py princeton-ms --per 3
      more interior pages from the Princeton manuscripts already sampled
  .venv/bin/python sample_extra.py princeton [--languages Urdu,Persian,Arabic,Sindhi]
      modern printed pages (pamphlets, booklets, ...) in those languages
  .venv/bin/python sample_extra.py wellcome [--queries letters,diary,...] [--n 8] [--per 3]
      Wellcome Collection archives (letters, notebooks, ledgers): modern handwriting
  .venv/bin/python sample_extra.py europeana --providers "University of Graz|..." [--queries Brief,letter]
      Europeana text records with IIIF images, by data provider (EUROPEANA_KEY, default api2demo)

Pages land in data/images/<id>.jpg at !512,512 (a level 0 server's listed
size or tiles, downscaled here) and are appended to data/pages.jsonl with
`source`. Already-present ids are skipped, so every command is resumable.
"""
import argparse
import concurrent.futures as cf
import glob
import hashlib
import io
import json
import os
import random
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from PIL import Image

ROOT = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(ROOT, "data")
IMAGES = os.path.join(DATA, "images")
PAGES = os.path.join(DATA, "pages.jsonl")
UA = "glamscribe-router-sampler/0.2 (research; polite)"
# a probe item kept out of training: its versos were the misrouted pages
HELD_OUT = {"00286d20-fffa-4203-b1d7-abb11a86ff23"}
lock = threading.Lock()


def curl(url, timeout):
    # uv's Python lacks some roots (figgy's SSL.com chain); curl uses the
    # system's trust store, still verifying
    import subprocess
    return subprocess.run(["curl", "-sfL", "--max-time", str(timeout), "-A", UA, url],
                          check=True, capture_output=True).stdout


def get(url, timeout=60, tries=4):
    for i in range(tries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.read()
        except urllib.error.URLError as e:
            if getattr(e, "code", None) in (401, 404, 410):  # restricted or gone: retrying won't help
                raise
            if "CERTIFICATE_VERIFY_FAILED" in str(e):
                return curl(url, timeout)
            if i == tries - 1:
                raise
            time.sleep(10 * (i + 1))
        except Exception as e:  # noqa: BLE001 - busy libraries answer 403/429/5xx
            if i == tries - 1:
                raise
            time.sleep(10 * (i + 1))
    return None


def get_json(url):
    return json.loads(get(url))


def label_of(x):
    if isinstance(x, str):
        return x
    if isinstance(x, dict):
        for v in x.values():
            return label_of(v)
    if isinstance(x, list) and x:
        return label_of(x[0])
    return ""


def canvases(m):
    """[(label, image service, width, height)] for a v2 or v3 manifest."""
    out = []
    if "sequences" in m:
        for c in m["sequences"][0].get("canvases", []):
            try:
                svc = c["images"][0]["resource"]["service"]
                svc = svc[0] if isinstance(svc, list) else svc
                out.append((label_of(c.get("label")), svc.get("@id") or svc.get("id"),
                            c.get("width"), c.get("height")))
            except (KeyError, IndexError, TypeError):
                pass
    else:
        for c in m.get("items", []):
            try:
                body = c["items"][0]["items"][0]["body"]
                body = body[0] if isinstance(body, list) else body
                svc = body["service"][0]
                out.append((label_of(c.get("label")), svc.get("@id") or svc.get("id"),
                            c.get("width"), c.get("height")))
            except (KeyError, IndexError, TypeError):
                pass
    return [c for c in out if c[1]]


def thumb(service):
    """The image at most 512 px on its longest side (JPEG bytes)."""
    service = service.rstrip("/")
    try:
        data = get(f"{service}/full/!512,512/0/default.jpg", tries=2)
    except Exception:  # noqa: BLE001 - level 0: use a listed size
        info = get_json(f"{service}/info.json")
        sizes = sorted(info.get("sizes") or [], key=lambda s: max(s["width"], s["height"]))
        big = [s for s in sizes if max(s["width"], s["height"]) >= 512] or sizes[-1:]
        if big:
            s = big[0]
            v3 = "image/3" in json.dumps(info.get("@context", ""))
            size = f"{s['width']},{s['height']}" if v3 else f"{s['width']},"
            data = get(f"{service}/full/{size}/0/default.jpg")
        else:
            data = get(f"{service}/full/full/0/default.jpg")
    im = Image.open(io.BytesIO(data)).convert("RGB")
    im.thumbnail((512, 512), Image.LANCZOS)
    buf = io.BytesIO()
    im.save(buf, "JPEG", quality=90)
    return buf.getvalue()


def existing():
    if not os.path.exists(PAGES):
        return set()
    return {json.loads(l)["id"] for l in open(PAGES)}


def item_id_of(url):
    return hashlib.sha1(url.encode()).hexdigest()[:16]


def sample_manifest(url, source, per, have, meta=None, min_canvases=4):
    iid = (meta or {}).get("item_id") or item_id_of(url)
    if iid in HELD_OUT:
        return 0
    try:
        m = get_json(url)
    except Exception as e:  # noqa: BLE001
        print(f"skip {url}: {e}", flush=True)
        return 0
    cs = canvases(m)
    n = len(cs)
    if n < min_canvases:
        return 0
    rng = random.Random(f"extra:{url}")
    # interior pages: skip covers and endpapers (a short letter or card has none)
    lo, hi = (max(1, int(n * 0.08)), max(2, int(n * 0.95))) if n >= 4 else (0, n)
    picks = sorted(rng.sample(range(lo, hi), min(per, hi - lo)))
    added = 0
    for i in picks:
        pid = f"{iid}_{i:04d}"
        if pid in have:
            continue
        label, svc, w, h = cs[i]
        try:
            jpg = thumb(svc)
        except Exception as e:  # noqa: BLE001
            print(f"  image failed {pid}: {e}", flush=True)
            if getattr(e, "code", None) == 401:  # the item's images need a login
                break
            continue
        with open(os.path.join(IMAGES, pid + ".jpg"), "wb") as f:
            f.write(jpg)
        rec = {"id": pid, "item_id": iid, "manifest_url": url, "canvas_index": i, "num_canvases": n,
               "canvas_label": label, "image_service": svc, "width": w, "height": h,
               "item_label": label_of(m.get("label")), "languages": (meta or {}).get("languages", []),
               "source": source, "image": f"data/images/{pid}.jpg"}
        with lock:
            with open(PAGES, "a") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        added += 1
    print(f"{source}: +{added} from {label_of(m.get('label'))[:60]!r}", flush=True)
    return added


def run(jobs, workers):
    with cf.ThreadPoolExecutor(workers) as ex:
        total = sum(ex.map(lambda j: sample_manifest(*j), jobs))
    print(f"added {total} pages", flush=True)


def cmd_manifests(a):
    urls = [l.strip() for l in open(a.file) if l.strip() and not l.startswith("#")]
    have = existing()
    # one library's server at a time is gentlest: per-host workers stay low
    run([(u, a.source, a.per, have) for u in dict.fromkeys(urls)], a.workers)


IA_LANG = {"English": "English", "eng": "English", "fre": "French", "French": "French", "ger": "German",
           "German": "German", "spa": "Spanish", "ita": "Italian", "lat": "Latin", "dut": "Dutch",
           "por": "Portuguese"}


IA_DEFAULT_Q = ("mediatype:texts AND date:[1600-01-01 TO 1900-12-31] AND NOT collection:googlebooks "
         "AND NOT identifier:bub_gb_* AND (collection:americana OR collection:europeanlibraries "
         "OR collection:university_of_toronto OR collection:library_of_congress)")


def cmd_archive(a):
    q = a.query or IA_DEFAULT_Q
    url = ("https://archive.org/advancedsearch.php?" + urllib.parse.urlencode(
        {"q": q, "fl[]": ["identifier", "language"], "rows": a.n * 3, "output": "json",
         "sort[]": "random"}, doseq=True))
    docs = get_json(url)["response"]["docs"]
    docs = [d for d in docs if not d["identifier"].endswith("goog")][: a.n]
    have = existing()
    jobs = []
    for d in docs:
        lang = d.get("language")
        lang = lang[0] if isinstance(lang, list) and lang else lang
        meta = {"item_id": "ia_" + d["identifier"], "languages": [IA_LANG[lang]] if lang in IA_LANG else []}
        jobs.append((f"https://iiif.archive.org/iiif/3/{d['identifier']}/manifest.json", a.source,
                     a.per, have, meta))
    run(jobs, a.workers)


def cmd_princeton_ms(a):
    pages = [json.loads(l) for l in open(PAGES)]
    items = {}
    for p in pages:
        if p.get("source") is None and "Manuscript" in (p.get("formats") or []):
            items.setdefault(p["item_id"], p)
    have = existing()
    jobs = [(p["manifest_url"], "princeton_ms", a.per, have,
             {"item_id": iid, "languages": p.get("languages") or []}) for iid, p in sorted(items.items())]
    random.Random(a.seed).shuffle(jobs)
    run(jobs[: a.n], a.workers)


PDC_SEARCH = "https://digital-collections.princeton.edu/search"
PDC_ITEM = re.compile(r'href="/i/[^"]*/item/([0-9a-f-]{36})"')


def pdc_items(filters, pages=3):
    """Item ids from Princeton Digital Collections search result pages."""
    ids = []
    for page in range(1, pages + 1):
        qs = [("q", "")] + [(f"filter[{k}][]", v) for k, v in filters] + [("per_page", "50"), ("page", str(page))]
        body = get(PDC_SEARCH + "?" + urllib.parse.urlencode(qs)).decode("utf-8", "replace")
        found = list(dict.fromkeys(PDC_ITEM.findall(body)))
        ids += found
        if len(found) < 50:
            break
    return list(dict.fromkeys(ids))


def figgy_manifest(uuid):
    for kind in ("scanned_resources", "ephemera_folders"):
        url = f"https://figgy.princeton.edu/concern/{kind}/{uuid}/manifest"
        try:
            get_json(url)
            return url
        except Exception:  # noqa: BLE001 - the other kind
            pass
    return None


def eval_item_ids():
    ids = set()
    for p in glob.glob(os.path.join(os.path.dirname(ROOT), "evals", "pages*.json")):
        for e in json.load(open(p)):
            if isinstance(e, dict) and e.get("manifest_id"):
                ids.add(e["manifest_id"])
    return ids


def cmd_princeton(a):
    """Modern printed pages in the given languages and (non-manuscript)
    formats: Princeton's Urdu, Persian and Arabic holdings are mostly
    pamphlets and booklets, typeset (often InPage Nastaliq), which the
    router called manuscript once its Arabic-script manuscripts outnumbered
    them."""
    have = existing()
    taken = {json.loads(l)["item_id"] for l in open(PAGES)} | eval_item_ids()
    rng = random.Random(a.seed)
    jobs = []
    for lang in a.languages.split(","):
        cell = []
        for fmt in a.formats.split(","):
            cell += [(lang, fmt, i) for i in pdc_items([("language", lang), ("format", fmt)], a.result_pages)]
        cell = [c for c in dict.fromkeys(cell) if c[2] not in taken]
        rng.shuffle(cell)
        print(f"{lang}: {len(cell)} candidate items", flush=True)
        for lang_, fmt, uuid in cell[: a.n]:
            taken.add(uuid)
            jobs.append((lang_, fmt, uuid))

    def one(job):
        lang, fmt, uuid = job
        url = figgy_manifest(uuid)
        if not url:
            return 0
        return sample_manifest(url, f"princeton_{fmt.lower()}", a.per, have,
                               {"item_id": uuid, "languages": [lang]})
    with cf.ThreadPoolExecutor(a.workers) as ex:
        total = sum(ex.map(one, jobs))
    print(f"added {total} pages", flush=True)


WELLCOME = "https://api.wellcomecollection.org/catalogue/v2/works"
EUROPEANA = "https://api.europeana.eu/record/v2/search.json"


def cmd_wellcome(a):
    """Wellcome Collection archives and manuscripts (workType h) found by
    each query: letters, notebooks, case books, ledgers... mostly modern
    handwriting, which the first sample had little of (148 pages)."""
    have = existing()
    rng = random.Random(a.seed)
    jobs, seen = [], set()
    for q in a.queries.split(","):
        url = WELLCOME + "?" + urllib.parse.urlencode(
            {"query": q, "workType": "h", "items.locations.locationType": "iiif-presentation",
             "include": "items", "pageSize": 100})
        works = get_json(url)["results"]
        rng.shuffle(works)
        k = 0
        for w in works:
            m = next((l["url"] for it in w.get("items", []) for l in it.get("locations", [])
                      if "/presentation/" in l.get("url", "")), None)
            if not m or m in seen:
                continue
            seen.add(m)
            jobs.append((m, f"wellcome", a.per, have, {"item_id": "wellcome_" + w["id"]}))
            k += 1
            if k >= a.n:
                break
        print(f"wellcome {q!r}: {k} items", flush=True)
    run(jobs, a.workers)


def cmd_europeana(a):
    """Text records with IIIF images from Europeana's data providers (many
    libraries and archives; `--providers` is a |-separated list of
    DATA_PROVIDER names), one search per query."""
    have = existing()
    rng = random.Random(a.seed)
    jobs, seen = [], set()
    for prov in a.providers.split("|"):
        for q in a.queries.split(","):
            qs = [("wskey", a.wskey), ("query", q), ("qf", "TYPE:TEXT"), ("qf", "sv_dcterms_conformsTo:*iiif*"),
                  ("qf", f'DATA_PROVIDER:"{prov}"'), ("rows", "100"), ("profile", "minimal")]
            try:
                items = get_json(EUROPEANA + "?" + urllib.parse.urlencode(qs)).get("items", [])
            except Exception as e:  # noqa: BLE001
                print(f"europeana {prov} {q!r}: {e}", flush=True)
                continue
            rng.shuffle(items)
            k = 0
            for r in items[: a.n]:
                if r["id"] in seen:
                    continue
                seen.add(r["id"])
                jobs.append((f"https://iiif.europeana.eu/presentation{r['id']}/manifest",
                             "europeana_" + re.sub(r"\W+", "_", prov.lower()).strip("_"), a.per, have,
                             {"item_id": "eu_" + re.sub(r"\W+", "_", r["id"]).strip("_")}, a.min_canvases))
                k += 1
            print(f"europeana {prov} {q!r}: {k} items", flush=True)
    run(jobs, a.workers)


def main():
    ap = argparse.ArgumentParser()
    sp = ap.add_subparsers(dest="cmd", required=True)
    s = sp.add_parser("manifests")
    s.add_argument("file")
    s.add_argument("--source", required=True)
    s.add_argument("--per", type=int, default=6)
    s.add_argument("--workers", type=int, default=2)
    s = sp.add_parser("archive")
    s.add_argument("--query", default=None, help="advancedsearch query (default: pre-1900 library scans)")
    s.add_argument("--source", default="internet_archive")
    s.add_argument("--n", type=int, default=120)
    s.add_argument("--per", type=int, default=3)
    s.add_argument("--seed", type=int, default=7)
    s.add_argument("--workers", type=int, default=4)
    s = sp.add_parser("princeton-ms")
    s.add_argument("--n", type=int, default=80)
    s.add_argument("--per", type=int, default=3)
    s.add_argument("--seed", type=int, default=7)
    s.add_argument("--workers", type=int, default=4)
    s = sp.add_parser("princeton")
    s.add_argument("--languages", default="Urdu,Persian,Arabic,Sindhi")
    s.add_argument("--formats", default="Pamphlets,Booklets,Reports,Brochures,Serials,Leaflets,Book")
    s.add_argument("--n", type=int, default=40, help="items per language")
    s.add_argument("--per", type=int, default=2)
    s.add_argument("--result-pages", type=int, default=2)
    s.add_argument("--seed", type=int, default=7)
    s.add_argument("--workers", type=int, default=4)
    s = sp.add_parser("wellcome")
    s.add_argument("--queries", default="letters,correspondence,diary,notebook,laboratory notebook,"
                                         "account book,ledger,recipe book,casebook,index cards,register,"
                                         "lecture notes,minutes,field notebook")
    s.add_argument("--n", type=int, default=8, help="items per query")
    s.add_argument("--per", type=int, default=3)
    s.add_argument("--seed", type=int, default=7)
    s.add_argument("--workers", type=int, default=3)
    s = sp.add_parser("europeana")
    s.add_argument("--providers", required=True)
    s.add_argument("--queries", default="*")
    s.add_argument("--n", type=int, default=10, help="items per provider and query")
    s.add_argument("--per", type=int, default=3)
    s.add_argument("--seed", type=int, default=7)
    s.add_argument("--workers", type=int, default=3)
    s.add_argument("--wskey", default=os.environ.get("EUROPEANA_KEY", "api2demo"))
    s.add_argument("--min-canvases", type=int, default=1, help="1 keeps single letters and cards")
    a = ap.parse_args()
    os.makedirs(IMAGES, exist_ok=True)
    {"manifests": cmd_manifests, "archive": cmd_archive, "princeton-ms": cmd_princeton_ms,
     "princeton": cmd_princeton, "wellcome": cmd_wellcome, "europeana": cmd_europeana}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
