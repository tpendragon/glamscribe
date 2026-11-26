"""OpenAI-chat-compatible HTTP wrapper around "classic" (non-VLM) OCR engines.

POST /v1/chat/completions  -- one image (base64 data URL in an image_url part); text prompt ignored.
                              The request `model` selects engine + language + options:
                                  tesseract:<lang>[+<lang>...][:psm=N]
                                  ppocrv6:<lang>[:size=tiny|small|medium]     (PaddleOCR 3.7 / paddlepaddle)
                                  rapidocr:<lang>[:size=tiny|small|medium]    (RapidOCR / ONNX Runtime)
                                  applevision:<lang>[:fast]                   (macOS only, via ocrmac)
GET  /health
GET  /v1/models

Response = OpenAI chat completion + a non-standard "lines" list [{bbox:[x0,y0,x1,y1], text, conf}].
Content = lines in reading order joined by "\n", with a blank line between blocks/paragraphs.
"""

from __future__ import annotations

import base64
import binascii
import io
import os
import re
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from typing import Any

import numpy as np
from fastapi import FastAPI, HTTPException
from PIL import Image, ImageOps

HERE = Path(__file__).resolve().parent
# Model caches live inside the project (gitignored) unless overridden.
os.environ.setdefault("PADDLE_PDX_CACHE_HOME", str(HERE / "models" / "paddlex"))
os.environ.setdefault("PADDLE_PDX_DISABLE_MODEL_SOURCE_CHECK", "True")
RAPID_MODEL_DIR = Path(os.environ.get("RAPIDOCR_MODEL_DIR", HERE / "models" / "rapidocr"))
TESSERACT = os.environ.get("TESSERACT_CMD", "tesseract")
# Optional tessdata dir (e.g. tessdata_best files in ./tessdata). Falls back to tesseract's built-in path.
TESSDATA = os.environ.get("TESSDATA_PREFIX") or (str(HERE / "tessdata") if (HERE / "tessdata").is_dir() else None)
DEFAULT_SIZE = os.environ.get("PPOCR_SIZE", "medium")
MERGE_GAP = float(os.environ.get("FRAGMENT_MERGE_GAP", "0.8"))  # x line-height
PADDLE_THREADS = int(os.environ.get("PADDLE_CPU_THREADS", "10"))

app = FastAPI(title="classic-ocr-server")

# --------------------------------------------------------------------------------------------
# Language tables
# --------------------------------------------------------------------------------------------

# Common aliases accepted for every engine; mapped to each engine's own key below.
_ALIASES = {
    "eng": "en", "english": "en",
    "spa": "es", "spanish": "es",
    "rus": "ru", "russian": "ru",
    "ukr": "uk", "ua": "uk",
    "ara": "ar", "arabic": "ar",
    "urd": "ur", "fas": "fa", "per": "fa",
    "jpn": "japan", "ja": "japan", "jp": "japan", "jpn_vert": "japan",
    "chi_tra": "chinese_cht", "zh_tw": "chinese_cht", "chi_tra_vert": "chinese_cht",
    "chi_sim": "ch", "zh": "ch",
    "fra": "fr", "french": "fr", "deu": "de", "german": "de",
}

# PP-OCRv6 (det+rec) covers: ch, chinese_cht, en, japan, and Latin-script languages.
# Cyrillic / Arabic-script / Devanagari / Korean / Thai / Greek have NO v6 recogniser: for those we
# pair the PP-OCRv6 detector with the PP-OCRv5 mobile script-specific recogniser.
_V5_REC_SCRIPT = {
    "ru": "eslav", "uk": "eslav", "be": "eslav",
    "bg": "cyrillic", "sr": "cyrillic", "rs_cyrillic": "cyrillic", "mn": "cyrillic", "kk": "cyrillic",
    "ar": "arabic", "fa": "arabic", "ur": "arabic", "ug": "arabic", "ps": "arabic", "ku": "arabic",
    "hi": "devanagari", "mr": "devanagari", "ne": "devanagari",
    "korean": "korean", "ko": "korean", "th": "th", "el": "el", "ta": "ta", "te": "te",
}
# PP-OCRv6 Latin-script languages (paddleocr._utils.langs.LATIN_LANGS minus "pi", PaddleOCR 3.7).
_V6_LATIN = frozenset("""af az bs ca cs cy da de es et eu fi fr french ga german gl hr hu id is it ku la lb lt lv mi ms
mt nl no oc pl pt qu rm ro rs_latin sk sl sq sv sw tl tr uz vi""".split())
_V6_LANGS = frozenset({"ch", "chinese_cht", "en", "japan"}) | _V6_LATIN
_RTL = {"ar", "fa", "ur", "ug", "ps", "ku", "he"}
_VERTICAL_HINT = {"japan", "chinese_cht"}  # columns may be vertical; detected per page from box shapes


def _norm_lang(lang: str) -> str:
    lang = lang.strip().lower()
    return _ALIASES.get(lang, lang)


# --------------------------------------------------------------------------------------------
# Image decoding
# --------------------------------------------------------------------------------------------

def _extract_image(body: dict[str, Any]) -> Image.Image:
    for msg in reversed(body.get("messages") or []):
        content = msg.get("content")
        if not isinstance(content, list):
            continue
        for part in content:
            if isinstance(part, dict) and part.get("type") == "image_url":
                url = part.get("image_url")
                url = url.get("url") if isinstance(url, dict) else url
                if not isinstance(url, str):
                    continue
                data = url.split(",", 1)[1] if url.startswith("data:") else url
                try:
                    raw = base64.b64decode(data, validate=False)
                    img = Image.open(io.BytesIO(raw))
                    img = ImageOps.exif_transpose(img)
                    return img.convert("RGB")
                except (binascii.Error, OSError) as e:
                    raise HTTPException(400, f"could not decode image: {e}") from e
    raise HTTPException(400, "no image_url content part found")


# --------------------------------------------------------------------------------------------
# Reading order for line-level engines (XY-cut over line boxes)
# --------------------------------------------------------------------------------------------

def _gaps(intervals: list[tuple[float, float]], min_gap: float) -> list[float]:
    """Cut positions in the 1-D projection where a gap of at least min_gap exists."""
    iv = sorted(intervals)
    cuts, end = [], iv[0][1]
    for a, b in iv[1:]:
        if a - end >= min_gap:
            cuts.append((a + end) / 2)
        end = max(end, b)
    return cuts


def _split(idx: list[int], boxes: np.ndarray, axis: int, min_gap: float) -> list[list[int]] | None:
    lo, hi = (0, 2) if axis == 0 else (1, 3)
    cuts = _gaps([(boxes[i, lo], boxes[i, hi]) for i in idx], min_gap)
    if not cuts:
        return None
    groups: list[list[int]] = [[] for _ in range(len(cuts) + 1)]
    for i in idx:
        c = (boxes[i, lo] + boxes[i, hi]) / 2
        groups[sum(c > x for x in cuts)].append(i)
    return [g for g in groups if g]


def reading_order(boxes: np.ndarray, rtl: bool = False, vertical: bool = False) -> list[list[int]]:
    """Return blocks (lists of line indices) in reading order.

    Horizontal text: recursive XY-cut, preferring column (x) cuts; columns L->R (R->L for RTL),
    rows top->bottom. Vertical text (CJK): row (y) cuts first, then columns right->left.
    """
    if len(boxes) == 0:
        return []
    heights = boxes[:, 3] - boxes[:, 1]
    widths = boxes[:, 2] - boxes[:, 0]
    char = float(np.median(widths if vertical else heights)) or 1.0
    blocks: list[list[int]] = []

    def leaf(idx: list[int]) -> list[int]:
        if vertical:
            return sorted(idx, key=lambda i: (-(boxes[i, 0] + boxes[i, 2]) / 2, boxes[i, 1]))
        # group into text lines by y-centre, then x within a line
        idx = sorted(idx, key=lambda i: (boxes[i, 1] + boxes[i, 3]) / 2)
        rows: list[list[int]] = []
        for i in idx:
            cy = (boxes[i, 1] + boxes[i, 3]) / 2
            if rows and abs(cy - np.mean([(boxes[j, 1] + boxes[j, 3]) / 2 for j in rows[-1]])) < 0.5 * char:
                rows[-1].append(i)
            else:
                rows.append([i])
        out: list[int] = []
        for r in rows:
            out += sorted(r, key=lambda i: boxes[i, 0], reverse=rtl)
        return out

    def rec(idx: list[int], depth: int) -> None:
        if len(idx) <= 1 or depth > 30:
            blocks.append(leaf(idx))
            return
        col_axis, row_axis = 0, 1
        order = [(row_axis, 0.6 * char), (col_axis, 0.8 * char)] if vertical else [(col_axis, 0.8 * char), (row_axis, 0.6 * char)]
        for axis, gap in order:
            groups = _split(idx, boxes, axis, gap)
            if groups and len(groups) > 1:
                if axis == 0 and (rtl or vertical):
                    groups = groups[::-1]
                for g in groups:
                    rec(g, depth + 1)
                return
        blocks.append(leaf(idx))

    rec(list(range(len(boxes))), 0)
    return blocks


def _merge_small_blocks(blocks: list[list[int]], boxes: np.ndarray, vertical: bool) -> list[list[int]]:
    """XY-cut row splits are per text line; re-join consecutive rows into paragraphs unless the gap is large."""
    if not blocks:
        return blocks
    heights = boxes[:, 3] - boxes[:, 1]
    lh = float(np.median(heights)) or 1.0
    out = [blocks[0]]
    for b in blocks[1:]:
        prev = out[-1]
        if vertical:
            out.append(b)
            continue
        p0, p1 = boxes[prev, 0].min(), boxes[prev, 2].max()
        b0, b1 = boxes[b, 0].min(), boxes[b, 2].max()
        x_overlap = min(p1, b1) - max(p0, b0)
        gap = boxes[b, 1].min() - boxes[prev, 3].max()
        if x_overlap > 0.3 * min(p1 - p0, b1 - b0) and 0 <= gap < 0.9 * lh:
            out[-1] = prev + b
        else:
            out.append(b)
    return out


def _merge_fragments(lines: list[dict[str, Any]], rtl: bool, joiner: str) -> list[dict[str, Any]]:
    """Join same-line fragments (e.g. Apple Vision splits a line at wide word gaps) so XY-cut doesn't
    mistake the gap for a column gutter. Horizontal text only."""
    lines = sorted(lines, key=lambda l: (l["bbox"][0]))
    out: list[dict[str, Any]] = []
    for l in lines:
        x0, y0, x1, y1 = l["bbox"]
        h = y1 - y0
        best = None
        for m in out:
            a0, b0, a1, b1 = m["bbox"]
            mh = b1 - b0
            ov = min(y1, b1) - max(y0, b0)
            gap = x0 - a1
            if ov > 0.6 * min(h, mh) and -0.2 * h < gap < MERGE_GAP * min(h, mh) and max(h, mh) < 1.6 * min(h, mh):
                best = m
                break
        if best is None:
            out.append(dict(l))
            continue
        a0, b0, a1, b1 = best["bbox"]
        best["text"] = (l["text"] + joiner + best["text"]) if rtl else (best["text"] + joiner + l["text"])
        best["bbox"] = [min(a0, x0), min(b0, y0), max(a1, x1), max(b1, y1)]
        best["conf"] = round(min(best["conf"], l["conf"]), 4)
    return out


def _assemble(lines: list[dict[str, Any]], rtl: bool, vertical_hint: bool) -> tuple[str, list[dict[str, Any]]]:
    """Order engine line results (bbox x0,y0,x1,y1) and join into text."""
    lines = [l for l in lines if l["text"].strip()]
    if not lines:
        return "", []
    boxes = np.array([l["bbox"] for l in lines], dtype=float)
    vertical = False
    if vertical_hint:
        w = boxes[:, 2] - boxes[:, 0]
        h = boxes[:, 3] - boxes[:, 1]
        vertical = float(np.mean(h > 1.5 * w)) > 0.5
    if not vertical:
        lines = _merge_fragments(lines, rtl, "" if vertical_hint else " ")
        boxes = np.array([l["bbox"] for l in lines], dtype=float)
    blocks = _merge_small_blocks(reading_order(boxes, rtl=rtl, vertical=vertical), boxes, vertical)
    ordered, paras = [], []
    for b in blocks:
        paras.append("\n".join(lines[i]["text"] for i in b))
        ordered += [lines[i] for i in b]
    return "\n\n".join(paras), ordered


def _poly_to_bbox(poly) -> list[int]:
    p = np.asarray(poly, dtype=float).reshape(-1, 2)
    return [int(p[:, 0].min()), int(p[:, 1].min()), int(p[:, 0].max()), int(p[:, 1].max())]


# --------------------------------------------------------------------------------------------
# Engines
# --------------------------------------------------------------------------------------------

def _is_crop(img: Image.Image) -> bool:
    """Heuristic: a cropped layout region rather than a full page."""
    w, h = img.size
    ar = w / h
    return max(w, h) < 1000 or ar > 2.2 or ar < 0.3


def run_tesseract(img: Image.Image, langs: str, opts: dict[str, str]) -> tuple[str, list[dict[str, Any]]]:
    crop = _is_crop(img)
    vert = "_vert" in langs
    psm = opts.get("psm") or ("5" if (vert and crop) else "6" if crop else "3")
    scale = 1.0
    if min(img.size) < 300 or (crop and img.size[1] < 120):
        scale = 2.0  # tesseract likes ~30px x-height; upscale small crops
        img = img.resize((int(img.width * scale), int(img.height * scale)), Image.LANCZOS)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    cmd = [TESSERACT, "stdin", "stdout", "-l", langs, "--psm", str(psm), "--oem", opts.get("oem", "1")]
    if TESSDATA:
        cmd += ["--tessdata-dir", TESSDATA]
    cmd += ["-c", "preserve_interword_spaces=0", "tsv"]
    env = dict(os.environ, OMP_THREAD_LIMIT=os.environ.get("OMP_THREAD_LIMIT", "4"))
    p = subprocess.run(cmd, input=buf.getvalue(), capture_output=True, env=env, timeout=300)
    if p.returncode != 0:
        raise HTTPException(500, f"tesseract failed: {p.stderr.decode(errors='replace')[-500:]}")
    # TSV: level page_num block_num par_num line_num word_num left top width height conf text
    groups: dict[tuple[int, int, int], dict[str, Any]] = {}
    order: list[tuple[int, int, int]] = []
    for row in p.stdout.decode("utf-8", errors="replace").splitlines()[1:]:
        f = row.split("\t")
        if len(f) < 12 or f[0] != "5":
            continue
        word = f[11].strip()
        if not word:
            continue
        key = (int(f[2]), int(f[3]), int(f[4]))
        x, y, w, h, conf = int(f[6]), int(f[7]), int(f[8]), int(f[9]), float(f[10])
        if key not in groups:
            groups[key] = {"words": [], "box": [x, y, x + w, y + h], "confs": []}
            order.append(key)
        g = groups[key]
        g["words"].append(word)
        g["confs"].append(conf)
        b = g["box"]
        g["box"] = [min(b[0], x), min(b[1], y), max(b[2], x + w), max(b[3], y + h)]
    sep = "" if any(l in langs for l in ("jpn", "chi_")) else " "
    lines, paras, cur, last_par = [], [], [], None
    for key in order:
        g = groups[key]
        text = sep.join(g["words"])
        bbox = [int(v / scale) for v in g["box"]]
        lines.append({"bbox": bbox, "text": text, "conf": round(float(np.mean(g["confs"])) / 100, 4)})
        par = key[:2]
        if last_par is not None and par != last_par:
            paras.append("\n".join(cur))
            cur = []
        cur.append(text)
        last_par = par
    if cur:
        paras.append("\n".join(cur))
    return "\n\n".join(paras), lines


# ---- PaddleOCR (paddlepaddle backend) ----

_paddle_cache: dict[tuple[str, str], Any] = {}
_paddle_lock = threading.Lock()


def _paddle_models(lang: str, size: str) -> tuple[str, str]:
    det = f"PP-OCRv6_{size}_det"
    if lang in _V6_LANGS:
        return det, f"PP-OCRv6_{size}_rec"
    script = _V5_REC_SCRIPT.get(lang)
    if script is None:
        raise HTTPException(400, f"ppocrv6: unsupported language {lang!r}")
    return det, f"{script}_PP-OCRv5_mobile_rec"


def run_paddle(img: Image.Image, lang: str, opts: dict[str, str]) -> tuple[str, list[dict[str, Any]]]:
    size = opts.get("size", DEFAULT_SIZE)
    det, rec = _paddle_models(lang, size)
    with _paddle_lock:
        if (det, rec) not in _paddle_cache:
            try:
                from paddleocr import PaddleOCR  # heavy import, lazy
            except ImportError as e:
                raise HTTPException(400, "ppocrv6 engine not installed (uv sync --group paddle); use rapidocr:*") from e

            _paddle_cache[(det, rec)] = PaddleOCR(
                text_detection_model_name=det,
                text_recognition_model_name=rec,
                use_doc_orientation_classify=False,
                use_doc_unwarping=False,
                use_textline_orientation=False,
                device="cpu",
                cpu_threads=PADDLE_THREADS,
            )
        ocr = _paddle_cache[(det, rec)]
        res = ocr.predict(np.asarray(img)[:, :, ::-1].copy())[0]
    r = res.json["res"]
    lines = [
        {"bbox": _poly_to_bbox(poly), "text": t, "conf": round(float(s), 4)}
        for poly, t, s in zip(r["rec_polys"], r["rec_texts"], r["rec_scores"])
    ]
    return _assemble(lines, rtl=lang in _RTL, vertical_hint=lang in _VERTICAL_HINT)


# ---- RapidOCR (ONNX Runtime backend, same PP-OCR model family) ----

_rapid_cache: dict[tuple, Any] = {}
_rapid_lock = threading.Lock()


def _rapid_params(lang: str, size: str) -> dict[str, Any]:
    from rapidocr import EngineType, LangDet, LangRec, ModelType, OCRVersion  # type: ignore

    sz = {"tiny": ModelType.TINY, "small": ModelType.SMALL, "medium": ModelType.MEDIUM}[size]
    params: dict[str, Any] = {
        "Global.log_level": "warning",
        "Global.model_root_dir": str(RAPID_MODEL_DIR),
        "Global.use_cls": False,
        "Global.text_score": float(os.environ.get("RAPIDOCR_TEXT_SCORE", "0.5")),  # drop low-confidence lines
        "Global.max_side_len": 2400,
        "Det.engine_type": EngineType.ONNXRUNTIME,
        "Det.ocr_version": OCRVersion.PPOCRV6,
        "Det.model_type": sz,
        "Det.lang_type": LangDet.CH,  # v6 det is multilingual; routing only accepts a v6 lang key
        "Rec.engine_type": EngineType.ONNXRUNTIME,
    }
    if lang in _V6_LANGS:
        rec_lang = LangRec(lang) if lang in {"ch", "chinese_cht", "en", "japan"} else lang
        params.update({"Rec.ocr_version": OCRVersion.PPOCRV6, "Rec.model_type": sz, "Rec.lang_type": rec_lang})
    elif lang in _V5_REC_SCRIPT:
        params.update({"Rec.ocr_version": OCRVersion.PPOCRV5, "Rec.model_type": ModelType.MOBILE,
                       "Rec.lang_type": LangRec(_V5_REC_SCRIPT[lang])})
    else:
        raise HTTPException(400, f"rapidocr: unsupported language {lang!r}")
    return params


def run_rapid(img: Image.Image, lang: str, opts: dict[str, str]) -> tuple[str, list[dict[str, Any]]]:
    size = opts.get("size", DEFAULT_SIZE)
    key = (lang, size)
    with _rapid_lock:
        if key not in _rapid_cache:
            from rapidocr import RapidOCR  # type: ignore

            RAPID_MODEL_DIR.mkdir(parents=True, exist_ok=True)
            _rapid_cache[key] = RapidOCR(params=_rapid_params(lang, size))
        out = _rapid_cache[key](np.asarray(img)[:, :, ::-1].copy())
    lines = []
    if out.boxes is not None and out.txts is not None:
        for poly, t, s in zip(out.boxes, out.txts, out.scores):
            lines.append({"bbox": _poly_to_bbox(poly), "text": t, "conf": round(float(s), 4)})
    return _assemble(lines, rtl=lang in _RTL, vertical_hint=lang in _VERTICAL_HINT)


# ---- Apple Vision (macOS only) ----

_VISION_LANG = {"en": "en-US", "es": "es-ES", "ru": "ru-RU", "uk": "uk-UA", "ar": "ar-SA", "ur": "ar-SA",
                "fa": "ar-SA", "japan": "ja-JP", "chinese_cht": "zh-Hant", "ch": "zh-Hans", "fr": "fr-FR",
                "de": "de-DE", "korean": "ko-KR", "ko": "ko-KR"}
_vision_lock = threading.Lock()


def run_vision(img: Image.Image, lang: str, opts: dict[str, str]) -> tuple[str, list[dict[str, Any]]]:
    if sys.platform != "darwin":
        raise HTTPException(400, "applevision is only available on macOS")
    from ocrmac import ocrmac  # type: ignore

    prefs = [_VISION_LANG.get(l, l) for l in lang.split("+")]
    level = "fast" if "fast" in opts else "accurate"
    with _vision_lock:
        res = ocrmac.text_from_image(img, recognition_level=level, language_preference=prefs)
    W, H = img.size
    lines = []
    for text, conf, (x, y, w, h) in res:  # normalised, origin bottom-left
        lines.append({"bbox": [int(x * W), int((1 - y - h) * H), int((x + w) * W), int((1 - y) * H)],
                      "text": text, "conf": round(float(conf), 4)})
    first = lang.split("+")[0]
    return _assemble(lines, rtl=first in _RTL, vertical_hint=first in _VERTICAL_HINT)


# --------------------------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------------------------

ENGINES = {"tesseract": run_tesseract, "ppocrv6": run_paddle, "paddle": run_paddle,
           "rapidocr": run_rapid, "applevision": run_vision, "vision": run_vision}


def parse_model(model: str) -> tuple[str, str, dict[str, str]]:
    parts = (model or "").split(":")
    engine = parts[0].strip().lower()
    if engine not in ENGINES:
        raise HTTPException(400, f"unknown engine {engine!r}; expected one of {sorted(set(ENGINES))}")
    lang = parts[1] if len(parts) > 1 and parts[1] else ("eng" if engine == "tesseract" else "en")
    opts: dict[str, str] = {}
    for p in parts[2:]:
        k, _, v = p.partition("=")
        opts[k.strip().lower()] = v.strip()
    if engine != "tesseract":
        lang = "+".join(_norm_lang(l) for l in lang.split("+"))
        if engine not in ("applevision", "vision"):
            lang = lang.split("+")[0]  # PP-OCR engines use one recogniser
    if "size" in opts and opts["size"] not in ("tiny", "small", "medium"):
        raise HTTPException(400, "size must be tiny|small|medium")
    return engine, lang, opts


@app.get("/health")
def health() -> dict[str, Any]:
    try:
        v = subprocess.run([TESSERACT, "--version"], capture_output=True, timeout=10).stdout.decode().splitlines()[0]
    except Exception as e:  # noqa: BLE001
        v = f"unavailable: {e}"
    return {"status": "ok", "tesseract": v, "tessdata": TESSDATA or "builtin",
            "loaded": {"ppocrv6": [list(k) for k in _paddle_cache], "rapidocr": [list(k) for k in _rapid_cache]}}


@app.get("/v1/models")
def models() -> dict[str, Any]:
    ids = ["tesseract:eng", "tesseract:spa+eng", "tesseract:rus", "tesseract:ukr", "tesseract:ara",
           "tesseract:urd", "tesseract:fas", "tesseract:jpn", "tesseract:jpn_vert", "tesseract:chi_tra_vert",
           "ppocrv6:en", "ppocrv6:es", "ppocrv6:ru", "ppocrv6:uk", "ppocrv6:ar", "ppocrv6:ur", "ppocrv6:fa",
           "ppocrv6:japan", "ppocrv6:chinese_cht",
           "rapidocr:en", "rapidocr:es", "rapidocr:ru", "rapidocr:ar", "rapidocr:ur", "rapidocr:japan",
           "applevision:en", "applevision:es", "applevision:ru", "applevision:ar", "applevision:japan"]
    return {"object": "list", "data": [{"id": i, "object": "model", "owned_by": "local"} for i in ids]}


@app.post("/v1/chat/completions")
def chat(body: dict[str, Any]) -> dict[str, Any]:
    model = body.get("model") or "tesseract:eng"
    engine, lang, opts = parse_model(model)
    img = _extract_image(body)
    t0 = time.time()
    text, lines = ENGINES[engine](img, lang, opts)
    elapsed = time.time() - t0
    return {
        "id": f"chatcmpl-{uuid.uuid4().hex[:16]}",
        "object": "chat.completion",
        "created": int(time.time()),
        "model": model,
        "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 0, "completion_tokens": len(re.findall(r"\S+", text)), "total_tokens": len(re.findall(r"\S+", text))},
        "lines": lines,
        "timing": {"seconds": round(elapsed, 3)},
    }
