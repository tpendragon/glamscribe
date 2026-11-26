"""OpenAI-chat-compatible HTTP wrapper around Kraken HTR for medieval manuscripts.

POST /v1/chat/completions  -- one image (base64 data URL in an image_url part); text prompt ignored.
                              `model` picks the recognition model, optionally with options:
                                  kraken:<name>[:seg=general|bundled][:dir=lr|rl]
                              e.g. "kraken:catmus-medieval", "kraken:hebrew", "kraken:greek".
GET  /health
GET  /v1/models

Pipeline: Kraken baseline layout analysis (BLLA) -> line recognition with the chosen model.
Response = OpenAI chat completion + non-standard "lines": [{baseline, boundary, text, conf}],
content = recognised lines in reading order joined by "\n".
If BLLA finds no line (typical for a tight crop of a single line) the whole image is recognised
as one line.
"""

from __future__ import annotations

import base64
import binascii
import io
import logging
import os
import re
import threading
import time
import uuid
import warnings
from pathlib import Path
from typing import Any

from fastapi import FastAPI, HTTPException
from PIL import Image, ImageOps, ImageStat

warnings.filterwarnings("ignore")  # coremltools/lightning are very chatty on import

from kraken.configs import RecognitionInferenceConfig, SegmentationInferenceConfig  # noqa: E402
from kraken.containers import BaselineLine, Segmentation  # noqa: E402
from kraken.tasks import RecognitionTaskModel, SegmentationTaskModel  # noqa: E402

log = logging.getLogger("htr_server")
HERE = Path(__file__).resolve().parent
MODEL_DIR = Path(os.environ.get("HTR_MODEL_DIR", HERE / "models"))
# Device for kraken (lightning accelerator): "cpu" (default; ~1-2 s/page rec, ~7 s seg on M1 Ultra)
# or "mps". CPU is the default because the GPU is shared and kraken's CTC nets are small.
ACCEL = os.environ.get("KRAKEN_DEVICE", "cpu")
THREADS = int(os.environ.get("KRAKEN_THREADS", "8"))
BATCH = int(os.environ.get("KRAKEN_BATCH", "16"))
MAX_SIDE = int(os.environ.get("HTR_MAX_SIDE", "3500"))  # downscale huge scans (BLLA works at ~1800px anyway)

# Recognition models: id -> (file in MODEL_DIR, default text direction, notes)
RECOGNIZERS: dict[str, dict[str, Any]] = {
    "catmus-medieval": {"file": "catmus-medieval-1.6.2.mlmodel", "dir": "lr",
                        "notes": "CATMuS Medieval 1.6.2 (Latin+Romance bookhands 8th-16th c.), graphemic, abbreviations NOT expanded, NFD"},
    "catmus-medieval-1.5": {"file": "catmus-medieval-1.5.0.mlmodel", "dir": "lr",
                            "notes": "CATMuS Medieval 1.5.0 (older release), graphemic"},
    "tridis": {"file": "tridis-medieval.mlmodel", "dir": "lr",
               "notes": "TRIDIS (documentary Latin/Old French/Spanish 11th-16th c.), semi-diplomatic: abbreviations mostly EXPANDED"},
    "latin-expanded": {"file": "worms-latin-expanded.mlmodel", "dir": "lr",
                       "notes": "Burchards Dekret Digital, 11th-c. Caroline Latin, normalised/expanded output"},
    "hebrew": {"file": "biblia-hebrew-01.mlmodel", "dir": "rl", "seg": "bundled",  # fewer line fragments on our eval page
               "notes": "BiblIA_01 medieval Hebrew (Ashkenazi/Italian/Sephardi bookhands)"},
    "greek": {"file": "greek-minuscule-s9-12.mlmodel", "dir": "lr",
              "notes": "Greek minuscule 9th-12th c. (BBAW preview model), NFC"},
    "greek-meleagre": {"file": "meleagre-greek.mlmodel", "dir": "lr",
                       "notes": "Pal. gr. 23 (10th c.) fine-tune of CREMMA Medieval, NFD"},
    "greek-print": {"file": "cllg-greek-print.safetensors", "dir": "lr",
                    "notes": "CLLG polytonic Greek for PRINTED critical editions (not manuscripts)"},
    "ppocrv6-medium": {"file": "ppocrv6-medium.safetensors", "dir": "lr",
                       "notes": "Kraken 7.1 PP-OCRv6 multilingual base model (mixed conventions; meant for fine-tuning)"},
}
ALIASES = {"catmus": "catmus-medieval", "medieval": "catmus-medieval", "latin": "catmus-medieval",
           "biblia": "hebrew", "he": "hebrew", "grc": "greek", "el": "greek"}
SEGMENTERS = {"general": MODEL_DIR / "blla-general-2026.mlmodel", "bundled": None}  # None = kraken's built-in blla
DEFAULT_SEG = os.environ.get("HTR_SEG", "general")

app = FastAPI(title="htr-server")
_lock = threading.Lock()  # kraken models are not thread-safe; serialise inference
_seg_cache: dict[str, SegmentationTaskModel] = {}
_rec_cache: dict[str, RecognitionTaskModel] = {}


def _cfg_common() -> dict[str, Any]:
    if ACCEL == "cpu":
        return {"accelerator": "cpu", "device": 1, "num_threads": THREADS}
    return {"accelerator": ACCEL, "device": "auto", "num_threads": THREADS}


def _segmenter(name: str) -> SegmentationTaskModel:
    if name not in SEGMENTERS:
        raise HTTPException(400, f"unknown segmenter {name!r}; choose from {sorted(SEGMENTERS)}")
    if name not in _seg_cache:
        path = SEGMENTERS[name]
        if path is not None and not path.exists():
            log.warning("segmenter %s missing (%s); falling back to kraken's bundled blla", name, path)
            path = None
        _seg_cache[name] = SegmentationTaskModel.load_model(str(path) if path else None)
    return _seg_cache[name]


def _recognizer(name: str) -> RecognitionTaskModel:
    if name not in _rec_cache:
        path = MODEL_DIR / RECOGNIZERS[name]["file"]
        if not path.exists():
            raise HTTPException(503, f"model file {path.name} not found in {MODEL_DIR}; run ./fetch_models.sh")
        _rec_cache[name] = RecognitionTaskModel.load_model(str(path))
    return _rec_cache[name]


def _parse_model(model: str) -> tuple[str, str, str]:
    parts = (model or "kraken:catmus-medieval").split(":")
    if parts[0] == "kraken":
        parts = parts[1:]
    name = ALIASES.get(parts[0], parts[0]) if parts and parts[0] else "catmus-medieval"
    if name not in RECOGNIZERS:
        raise HTTPException(400, f"unknown model {model!r}; available: {['kraken:' + k for k in RECOGNIZERS]}")
    seg, direction = RECOGNIZERS[name].get("seg", DEFAULT_SEG), RECOGNIZERS[name]["dir"]
    for opt in parts[1:]:
        k, _, v = opt.partition("=")
        if k == "seg":
            seg = v
        elif k == "dir" and v in ("lr", "rl"):
            direction = v
        else:
            raise HTTPException(400, f"unknown model option {opt!r}")
    return name, seg, direction


def _extract_image(body: dict[str, Any]) -> Image.Image:
    for msg in body.get("messages") or []:
        content = msg.get("content")
        if not isinstance(content, list):
            continue
        for part in content:
            if isinstance(part, dict) and part.get("type") == "image_url":
                url = part["image_url"]["url"] if isinstance(part.get("image_url"), dict) else part.get("image_url")
                m = re.match(r"data:[^;,]*(;base64)?,(.*)", url or "", re.S)
                if not m:
                    raise HTTPException(400, "image_url must be a base64 data: URL")
                try:
                    raw = base64.b64decode(m.group(2), validate=False)
                    im = Image.open(io.BytesIO(raw))
                    im = ImageOps.exif_transpose(im)
                    im.load()
                except (binascii.Error, OSError) as e:
                    raise HTTPException(400, f"cannot decode image: {e}") from e
                return im
    raise HTTPException(400, "no image_url content part found")


def _prepare(im: Image.Image) -> Image.Image:
    im = im.convert("RGB")
    if max(im.size) > MAX_SIDE:
        s = MAX_SIDE / max(im.size)
        im = im.resize((round(im.width * s), round(im.height * s)), Image.LANCZOS)
    return im


def _whole_image_line(im: Image.Image) -> Segmentation:
    w, h = im.size
    line = BaselineLine(id="l0", baseline=[(0, int(h * 0.8)), (w - 1, int(h * 0.8))],
                        boundary=[(0, 0), (w - 1, 0), (w - 1, h - 1), (0, h - 1), (0, 0)])
    return Segmentation(type="baselines", imagename="", text_direction="horizontal-lr",
                        script_detection=False, lines=[line])


def _page_canvas(im: Image.Image) -> Image.Image:
    """BLLA rescales every input to a fixed height (~1800 px). A wide, short crop (a few lines cut
    from a page) would be blown up several times and segment into nothing, so paste it at the top
    of a page-shaped canvas filled with the crop's background colour. Coordinates are unchanged."""
    w, h = im.size
    if h >= 1.2 * w:
        return im
    bg = tuple(int(v) for v in ImageStat.Stat(im.crop((0, 0, w, max(1, h // 20)))).median)
    canvas = Image.new("RGB", (w, int(1.4 * w)), bg)
    canvas.paste(im, (0, 0))
    return canvas


def _run(im: Image.Image, name: str, seg_name: str, direction: str) -> tuple[list[dict[str, Any]], dict[str, float]]:
    timings: dict[str, float] = {}
    w, h = im.size
    single_line = w >= 5 * h and h <= 300  # looks like one cropped text line: skip layout analysis
    with _lock:
        rec_model = _recognizer(name)
        t = time.perf_counter()
        if single_line:
            work, seg = im, _whole_image_line(im)
        else:
            seg_model = _segmenter(seg_name)
            work = _page_canvas(im)
            pad = 16 if work is not im or min(im.size) <= 600 else 0
            seg_cfg = SegmentationInferenceConfig(text_direction=f"horizontal-{direction}", input_padding=pad,
                                                  **_cfg_common())
            seg = seg_model.predict(work, seg_cfg)
            if not seg.lines:
                work, seg = im, _whole_image_line(im)
        timings["segmentation_s"] = round(time.perf_counter() - t, 3)
        t = time.perf_counter()
        rec_cfg = RecognitionInferenceConfig(batch_size=BATCH, num_line_workers=0, **_cfg_common())
        records = list(rec_model.predict(work, seg, rec_cfg))
        timings["recognition_s"] = round(time.perf_counter() - t, 3)
    lines = []
    for r in records:
        text = (r.prediction or "").strip()
        if not text:
            continue
        conf = sum(r.confidences) / len(r.confidences) if r.confidences else None
        lines.append({
            "baseline": [list(map(int, p)) for p in (r.baseline or [])],
            "boundary": [list(map(int, p)) for p in (r.boundary or [])],
            "text": text,
            "conf": round(float(conf), 4) if conf is not None else None,
        })
    return lines, timings


@app.get("/health")
def health() -> dict[str, Any]:
    present = {k: (MODEL_DIR / v["file"]).exists() for k, v in RECOGNIZERS.items()}
    return {"status": "ok", "device": ACCEL, "loaded": sorted(_rec_cache), "models_present": present,
            "segmenter": DEFAULT_SEG, "general_segmenter_present": SEGMENTERS["general"].exists()}


@app.get("/v1/models")
def models() -> dict[str, Any]:
    return {"object": "list", "data": [
        {"id": f"kraken:{k}", "object": "model", "owned_by": "kraken", "available": (MODEL_DIR / v["file"]).exists(),
         "description": v["notes"]} for k, v in RECOGNIZERS.items()]}


@app.post("/v1/chat/completions")
def chat_completions(body: dict[str, Any]) -> dict[str, Any]:
    model = body.get("model") or "kraken:catmus-medieval"
    name, seg_name, direction = _parse_model(model)
    im = _prepare(_extract_image(body))
    t0 = time.perf_counter()
    lines, timings = _run(im, name, seg_name, direction)
    text = "\n".join(line["text"] for line in lines)
    return {
        "id": f"chatcmpl-{uuid.uuid4().hex[:24]}",
        "object": "chat.completion",
        "created": int(time.time()),
        "model": model,
        "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 0, "completion_tokens": len(text), "total_tokens": len(text)},
        "lines": lines,
        "timings": {**timings, "total_s": round(time.perf_counter() - t0, 3)},
    }
