#!/usr/bin/env python3
"""Teacher labelling for the page-type router, using a local VLM via Ollama.

Usage (from router/):
  .venv/bin/python label.py eval  --model qwen3.5:9b [--prompt v1]   # score teacher on 40 eval pages
  .venv/bin/python label.py label --model qwen3.5:9b [--prompt v1]   # label data/pages.jsonl -> data/labels.jsonl (resumable)
  .venv/bin/python label.py score data/teacher_eval/<file>.jsonl     # re-score a saved eval run

Images are downscaled to max 512px (same as the training thumbnails) and sent
base64 to /api/chat with a JSON-schema `format`, temperature 0, think=false.
Keep concurrency low (--workers 1..2): the GPU is shared with the OCR eval queue.
"""
import argparse
import base64
import collections
import concurrent.futures as cf
import glob
import io
import json
import os
import sys
import threading
import time
import urllib.request

from PIL import Image

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(ROOT)
DATA = os.path.join(ROOT, "data")
OLLAMA = os.environ.get("OLLAMA_URL", "http://localhost:11434") + "/api/chat"

SCRIPTS = ["latin", "cyrillic", "arabic", "han", "kana", "hangul", "greek", "hebrew",
           "devanagari", "bengali", "gurmukhi", "ethiopic", "other", "none"]
MATERIALS = ["printed", "typewritten", "handwritten_modern", "manuscript_premodern",
             "woodblock", "mixed_form", "none"]
LAYOUTS = ["simple", "multi_column", "complex", "table_or_toc", "image_only"]

SCHEMA = {
    "type": "object",
    "properties": {
        "scripts": {"type": "array", "items": {"type": "string", "enum": SCRIPTS}},
        "material": {"type": "string", "enum": MATERIALS},
        "layout": {"type": "string", "enum": LAYOUTS},
        "has_text": {"type": "boolean"},
        "rotated_text": {"type": "boolean"},
    },
    "required": ["scripts", "material", "layout", "has_text", "rotated_text"],
}

PROMPTS = {}
PROMPTS["v1"] = """You are classifying a scanned library page image to route it to the right OCR engine.
Return JSON with these fields:

scripts: every writing system with a meaningful amount of visible text on the page (ignore tiny stamps, library labels, color bars or rulers):
  latin, cyrillic, arabic (also Urdu, Persian, Ottoman, Pashto), han (Chinese characters/kanji), kana (Japanese hiragana/katakana),
  hangul, greek, hebrew (also Yiddish), devanagari (Hindi, Nepali, Sanskrit), bengali, gurmukhi (Punjabi), ethiopic (Ge'ez, Amharic),
  other (any other script: Tamil, Telugu, Sinhala, Armenian, Mayan glyphs...), none (no text at all).
material: how the main text was produced:
  printed (typeset/letterpress/offset/digital print, incl. photocopies of print),
  typewritten (typewriter or stencil-duplicated typescript),
  handwritten_modern (modern handwriting: letters, notes, diaries, hand-lettered signs, 19th-20th c.),
  manuscript_premodern (medieval, Islamic, Ethiopic, or other pre-modern hand-written codices and scrolls),
  woodblock (East Asian woodblock prints),
  mixed_form (a printed or typed form/document filled in or heavily annotated by hand),
  none (no text).
layout:
  simple (one block or one column of text, maybe with a heading, page number or a single picture),
  multi_column (two or more parallel text columns, newspaper-style),
  complex (posters, flyers, magazine pages, collages, comics, mixed text boxes and images),
  table_or_toc (tables, tabular forms, indexes, tables of contents with page numbers),
  image_only (a picture, photo, map or blank page with no real text; a short caption is ok).
has_text: true if there is any legible text (more than a few characters).
rotated_text: true only if significant text runs sideways (rotated 90 degrees) relative to the page, e.g. a sideways Latin-script table or vertical marginal notes. Normal vertical Chinese/Japanese columns are NOT rotated.
"""

PROMPTS["v2"] = PROMPTS["v1"] + """
Hints: look carefully at letter shapes. Arabic script is cursive with dots and connected letters, written right-to-left; Hebrew uses square separate letters;
Cyrillic has letters like Д Ж И Л Я Ы; Greek has α β γ δ λ π σ Ω. Devanagari, Bengali and Gurmukhi have a horizontal headline joining the letters.
Monospaced evenly spaced letters on a plain page mean typewritten. A page from a bound handwritten book with decorated initials or rubrics is manuscript_premodern.
"""

PROMPTS["v3"] = PROMPTS["v1"] + """
Hints for material: decide by the MAIN body text. Typewritten pages (20th century typescripts, carbon copies, mimeographed
reports, letters, news releases) have uniform monospaced letters in evenly spaced lines, often double-spaced, on a plain sheet,
in any script (Latin, Arabic/Urdu, Hebrew, Cyrillic...); pencil corrections or a printed letterhead do not change this: still typewritten.
Typeset print has proportional fonts, justified columns, bold/italic headings.
Use mixed_form only for pre-printed forms, certificates or ledgers with handwritten entries.
Old handwritten books (parchment, rubrics, decorated initials, Arabic/Ethiopic/Hebrew codices) are manuscript_premodern, not handwritten_modern.
A painting or photograph without text has material none.
"""

PROMPTS["v4"] = PROMPTS["v3"] + """
First answer monospaced_typewriter: true if the main body text is set in a monospaced typewriter face (every letter the same
width, like Courier; letters often slightly uneven in darkness or alignment), false for proportional print, handwriting or no text.
"""
# v4 adds an auxiliary field answered BEFORE material (field order matters for constrained decoding)
SCHEMA_V4 = {"type": "object",
             "properties": {"scripts": SCHEMA["properties"]["scripts"],
                            "monospaced_typewriter": {"type": "boolean"},
                            **{k: v for k, v in SCHEMA["properties"].items() if k != "scripts"}},
             "required": ["scripts", "monospaced_typewriter"] + SCHEMA["required"][1:]}
SCHEMAS = {"v4": SCHEMA_V4}

PROMPTS["v5"] = PROMPTS["v4"] + """
More script hints: Ethiopic (Ge'ez/Amharic) is a syllabary: each character is a base consonant shape with small attached
strokes, loops or feet, words separated by a two-dot colon (፡); typical of Ethiopian manuscripts in black and red ink.
Never call Ethiopic 'other', 'hebrew' or 'greek'.
Book covers, bindings, spines, blank or near-blank pages, and pages whose only writing is a small library shelf-mark label,
sticker, stamp or pencilled call number: has_text false, scripts ["none"], material none, layout image_only.
"""
SCHEMAS["v5"] = SCHEMA_V4

PRINT_LOCK = threading.Lock()


def log(*a):
    with PRINT_LOCK:
        print(*a, file=sys.stderr, flush=True)


def encode(path, max_side=512):
    im = Image.open(path).convert("RGB")
    im.thumbnail((max_side, max_side), Image.LANCZOS)
    buf = io.BytesIO()
    im.save(buf, "JPEG", quality=90)
    return base64.b64encode(buf.getvalue()).decode()


def ask(model, prompt_name, path, max_side=512, timeout=600):
    prompt = PROMPTS[prompt_name]
    body = {
        "model": model,
        "messages": [{"role": "user", "content": prompt, "images": [encode(path, max_side)]}],
        "format": SCHEMAS.get(prompt_name, SCHEMA),
        "stream": False,
        "think": False,
        "keep_alive": "30m",
        "options": {"temperature": 0, "num_predict": 200},
    }
    req = urllib.request.Request(OLLAMA, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=timeout) as r:
        resp = json.load(r)
    dt = time.time() - t0
    out = json.loads(resp["message"]["content"])
    return normalize(out), dt


def normalize(o):
    s = [x for x in dict.fromkeys(o.get("scripts") or []) if x in SCRIPTS]
    if len(s) > 1 and "none" in s:
        s.remove("none")
    if not s:
        s = ["none"]
    if o.get("monospaced_typewriter") and o.get("material") in ("printed", "handwritten_modern"):
        o = {**o, "material": "typewritten"}
    r = {"scripts": s, "material": o.get("material"), "layout": o.get("layout"),
         "has_text": bool(o.get("has_text")), "rotated_text": bool(o.get("rotated_text"))}
    # consistency rules: no text -> no script / material; "none" script -> no text
    if not r["has_text"] or s == ["none"]:
        r.update(has_text=False, scripts=["none"], material="none", rotated_text=False)
        if r["layout"] != "image_only":
            r["layout"] = "image_only"
    elif r["material"] == "none":
        r["material"] = "printed"
    return r


# ------------------------------------------------------------------ eval scoring
def load_eval_pages():
    pages = []
    for f in sorted(glob.glob(os.path.join(REPO, "evals", "pages*.json"))):
        for p in json.load(open(f)):
            pages.append({"id": p["id"], "category": p["category"],
                          "path": os.path.join(REPO, p["image"])})
    return pages


def score_eval(preds, key=None, verbose=True):
    """preds: {id: label-dict}. Returns dict of accuracies per head."""
    key = key or json.load(open(os.path.join(DATA, "eval_key.json")))
    hits = collections.Counter()
    n = collections.Counter()
    misses = []
    for pid, k in key.items():
        if pid.startswith("_") or pid not in preds:
            continue
        p = preds[pid]
        opt = set(k.get("scripts_opt", []))
        ps = set(p["scripts"]) - {"other"} - opt
        ok = ps == set(k["scripts"]) - opt
        hits["script"] += ok; n["script"] += 1
        if not ok:
            misses.append((pid, "script", p["scripts"], k["scripts"]))
        for head, kk in (("material", "material"), ("layout", "layout")):
            ok = p[head] in k[kk]
            hits[head] += ok; n[head] += 1
            if not ok:
                misses.append((pid, head, p[head], k[kk]))
        for head, kk in (("has_text", "has_text"), ("rotated_text", "rotated")):
            if k[kk] is None:
                continue
            ok = p[head] == k[kk]
            hits[head] += ok; n[head] += 1
            if not ok:
                misses.append((pid, head, p[head], k[kk]))
    acc = {h: hits[h] / n[h] for h in n}
    if verbose:
        for m in misses:
            print("  MISS %-32s %-12s pred=%s key=%s" % m)
        print("  " + "  ".join("%s=%.3f (%d/%d)" % (h, acc[h], hits[h], n[h]) for h in acc))
    return acc


# ------------------------------------------------------------------ language prior
LANG_SCRIPT = {
    "English": "latin", "Spanish": "latin", "French": "latin", "Portuguese": "latin", "German": "latin",
    "Latin": "latin", "Italian": "latin", "Spanish; Castilian": "latin", "Turkish": "latin",
    "Russian": "cyrillic", "Ukrainian": "cyrillic", "Belarusian": "cyrillic", "Bulgarian": "cyrillic",
    "Arabic": "arabic", "Urdu": "arabic", "Persian": "arabic", "Pushto |  Pashto": "arabic",
    "Turkish, Ottoman (1500-1928)": "arabic",
    "Hindi": "devanagari", "Nepali": "devanagari", "Sanskrit": "devanagari", "Marathi": "devanagari",
    "Bengali": "bengali", "Panjabi |  Punjabi": "gurmukhi", "Geez": "ethiopic", "Amharic": "ethiopic",
    "Greek, Modern (1453-)": "greek", "Greek, Ancient (to 1453)": "greek", "Hebrew": "hebrew", "Yiddish": "hebrew",
    "Chinese": "han", "Japanese": "han", "Korean": "hangul",
    "Tamil": "other", "Telugu": "other", "Sinhala": "other",
}


def prior_scripts(langs):
    return {LANG_SCRIPT[l] for l in langs if l in LANG_SCRIPT}


# ------------------------------------------------------------------ commands
def cmd_eval(a):
    pages = load_eval_pages()
    os.makedirs(os.path.join(DATA, "teacher_eval"), exist_ok=True)
    out = os.path.join(DATA, "teacher_eval", f"{a.model.replace(':', '_')}__{a.prompt}__{a.max_side}.jsonl")
    preds, times = {}, []

    def one(p):
        lab, dt = ask(a.model, a.prompt, p["path"], a.max_side)
        return p, lab, dt

    try:
        ask(a.model, a.prompt, pages[0]["path"], a.max_side)  # warm up / load model
    except Exception as e:  # noqa
        log("warmup failed:", e)
    with cf.ThreadPoolExecutor(a.workers) as ex, open(out, "w") as fh:
        for p, lab, dt in ex.map(one, pages):
            preds[p["id"]] = lab
            times.append(dt)
            fh.write(json.dumps({"id": p["id"], "dt": round(dt, 2), **lab}) + "\n")
    print(f"{a.model} prompt={a.prompt} side={a.max_side}: mean {sum(times)/len(times):.2f}s/page")
    score_eval(preds)


def cmd_probe(a):
    """Label specific page ids (or a deterministic sample by language) and print vs metadata prior."""
    pages = {p["id"]: p for p in (json.loads(l) for l in open(os.path.join(DATA, "pages.jsonl")))}
    ids = [l.strip() for l in open(a.ids) if l.strip()]
    for pid in ids:
        p = pages[pid]
        lab, dt = ask(a.model, a.prompt, os.path.join(ROOT, p["image"]), a.max_side)
        print(f"{pid[:13]} {dt:4.1f}s prior={sorted(prior_scripts(p['languages']))} -> {lab['scripts']} "
              f"{lab['material']} {lab['layout']} text={lab['has_text']} rot={lab['rotated_text']}", flush=True)


def cmd_score(a):
    preds = {}
    for line in open(a.file):
        r = json.loads(line)
        preds[r["id"]] = normalize(r)
    score_eval(preds)


def cmd_label(a):
    pages = [json.loads(l) for l in open(os.path.join(DATA, "pages.jsonl"))]
    out = os.path.join(DATA, "labels.jsonl")
    done = set()
    if os.path.exists(out):
        for l in open(out):
            try:
                done.add(json.loads(l)["id"])
            except Exception:
                pass
    todo = [p for p in pages if p["id"] not in done]
    if a.limit:
        todo = todo[: a.limit]
    log(f"{len(done)} already labelled, {len(todo)} to go with {a.model}/{a.prompt}")
    lock = threading.Lock()
    fh = open(out, "a")
    t0 = time.time()
    n = 0
    disagree = 0

    def one(p):
        for attempt in range(3):
            try:
                return p, *ask(a.model, a.prompt, os.path.join(ROOT, p["image"]), a.max_side)
            except Exception as e:  # noqa
                log(f"retry {p['id']}: {e}")
                time.sleep(5 * (attempt + 1))
        return p, None, 0

    with cf.ThreadPoolExecutor(a.workers) as ex:
        for p, lab, dt in ex.map(one, todo):
            if lab is None:
                continue
            prior = prior_scripts(p.get("languages") or [])
            flag = bool(prior) and lab["has_text"] and not (prior & set(lab["scripts"]))
            rec = {"id": p["id"], "item_id": p["item_id"], "image": p["image"], **lab,
                   "teacher": f"{a.model}/{a.prompt}", "dt": round(dt, 2),
                   "prior_scripts": sorted(prior), "prior_disagree": flag}
            with lock:
                fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
                fh.flush()
                n += 1
                disagree += flag
                if n % 25 == 0:
                    el = time.time() - t0
                    log(f"{n}/{len(todo)}  {el/n:.2f}s/page  eta {(len(todo)-n)*el/n/60:.0f} min  prior-disagree {disagree}")
    log(f"done: {n} labelled, {disagree} disagree with language prior")


def main():
    ap = argparse.ArgumentParser()
    sp = ap.add_subparsers(dest="cmd", required=True)
    for name in ("eval", "label"):
        s = sp.add_parser(name)
        s.add_argument("--model", default="qwen3.5:9b")
        s.add_argument("--prompt", default="v1", choices=None)
        s.add_argument("--max-side", type=int, default=512)
        s.add_argument("--workers", type=int, default=1)
        s.add_argument("--limit", type=int, default=0)
    s = sp.add_parser("probe")
    s.add_argument("ids")
    s.add_argument("--model", default="qwen3.5:9b")
    s.add_argument("--prompt", default="v5")
    s.add_argument("--max-side", type=int, default=512)
    s = sp.add_parser("score")
    s.add_argument("file")
    a = ap.parse_args()
    {"eval": cmd_eval, "label": cmd_label, "score": cmd_score, "probe": cmd_probe}[a.cmd](a)


if __name__ == "__main__":
    main()
