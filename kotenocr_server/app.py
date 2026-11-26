"""OpenAI-chat-compatible HTTP wrapper around NDL Kotenseki OCR-Lite.

POST /v1/chat/completions  -- one image (base64 data URL in an image_url part); text prompt ignored
GET  /health

The pipeline mirrors vendor/ndlkotenocr-lite/src/ocr.py:process():
RTMDet line detection -> NDL XML -> xy-cut reading order -> PARSeq line recognition.
"""

from __future__ import annotations

import base64
import io
import os
import sys
import threading
import time
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

sys.setrecursionlimit(5000)

import numpy as np
from fastapi import FastAPI, HTTPException
from PIL import Image, ImageOps
from yaml import safe_load

HERE = Path(__file__).resolve().parent
KOTEN_SRC = Path(os.environ.get("KOTENOCR_SRC", HERE / "vendor" / "ndlkotenocr-lite" / "src"))
if not (KOTEN_SRC / "ocr.py").is_file():
    raise RuntimeError(f"ndlkotenocr-lite not found at {KOTEN_SRC} (see README: clone into vendor/)")
sys.path.insert(0, str(KOTEN_SRC))

from ndl_parser import convert_to_xml_string3  # noqa: E402
from parseq import PARSEQ  # noqa: E402
from reading_order.xy_cut.eval import eval_xml  # noqa: E402
from rtmdet import RTMDet  # noqa: E402

MODEL_NAME = "ndlkotenocr-lite"
DET_WEIGHTS = KOTEN_SRC / "model" / "rtmdet-s-1280x1280.onnx"
DET_CLASSES = KOTEN_SRC / "config" / "ndl.yaml"
REC_WEIGHTS = KOTEN_SRC / "model" / "parseq-ndl-32x384-tiny-10.onnx"
REC_CLASSES = KOTEN_SRC / "config" / "NDLmoji.yaml"
REC_WORKERS = int(os.environ.get("KOTENOCR_REC_WORKERS", "4"))
# Small crops (e.g. a single region from a layout model) are padded with a
# background-coloured margin so the detector sees the text with some context
# instead of touching the image edge (RTMDet pads to square with black otherwise).
PAD_FRAC = float(os.environ.get("KOTENOCR_PAD_FRAC", "0.05"))
# The detector rescales the (square-padded) image to 1280px, so a small crop would make
# characters far larger than anything seen in training. Small inputs are therefore placed
# on a paper-coloured canvas of at least this many pixels (no rescaling), which keeps the
# character scale close to that of a full page scan. 0 disables.
MIN_CANVAS = int(os.environ.get("KOTENOCR_MIN_CANVAS", "1300"))
# The recogniser emits "□" for illustrations, borders and other non-text detections.
# Lines that are mostly "□" are excluded from the returned text (kept in "lines" with dropped=true).
DROP_UNKNOWN = os.environ.get("KOTENOCR_DROP_UNKNOWN", "1") != "0"
UNKNOWN_CHAR = "□"


def _is_junk(text: str) -> bool:
    if not text:
        return True
    return DROP_UNKNOWN and text.count(UNKNOWN_CHAR) / len(text) >= 0.5

detector = RTMDet(
    model_path=str(DET_WEIGHTS),
    class_mapping_path=str(DET_CLASSES),
    score_threshold=0.3,
    conf_thresold=0.3,
    iou_threshold=0.3,
    device="cpu",
)
with open(REC_CLASSES, encoding="utf-8") as f:
    _charlist = list(safe_load(f)["model"]["charset_train"])
recognizer = PARSEQ(model_path=str(REC_WEIGHTS), charlist=_charlist, device="cpu")
CLASSES = list(detector.classes.values())
_lock = threading.Lock()  # one image at a time; recognition is parallelised inside
_pool = ThreadPoolExecutor(max_workers=REC_WORKERS)

app = FastAPI(title="kotenocr_server")


def _decode_image(url: str) -> Image.Image:
    if url.startswith("data:"):
        try:
            _, b64 = url.split(",", 1)
        except ValueError:
            raise HTTPException(400, "malformed data URL")
    else:
        # also accept raw base64; remote URLs are deliberately not fetched
        if url.startswith(("http://", "https://")):
            raise HTTPException(400, "only base64 data URLs are supported")
        b64 = url
    try:
        with Image.open(io.BytesIO(base64.b64decode(b64))) as src:
            return ImageOps.exif_transpose(src).convert("RGB")
    except Exception as e:  # noqa: BLE001
        raise HTTPException(400, f"cannot decode image: {e}")


def _extract_image_url(body: dict[str, Any]) -> str:
    for msg in body.get("messages") or []:
        content = msg.get("content")
        if isinstance(content, list):
            for part in content:
                if isinstance(part, dict) and part.get("type") == "image_url":
                    iu = part.get("image_url")
                    url = iu.get("url") if isinstance(iu, dict) else iu
                    if url:
                        return url
    raise HTTPException(400, "no image_url content part found")


def _pad(img: np.ndarray) -> tuple[np.ndarray, int]:
    h, w = img.shape[:2]
    p = int(round(max(h, w) * PAD_FRAC))
    p = max(p, (MIN_CANVAS - max(h, w)) // 2)
    if p <= 0:
        return img, 0
    # median border colour approximates the paper colour
    border = np.concatenate([img[0], img[-1], img[:, 0], img[:, -1]])
    color = np.median(border, axis=0).astype(np.uint8)
    out = np.empty((h + 2 * p, w + 2 * p, 3), dtype=np.uint8)
    out[:] = color
    out[p : p + h, p : p + w] = img
    return out, p


def run_ocr(pil: Image.Image) -> dict[str, Any]:
    t0 = time.perf_counter()
    orig = np.array(pil)
    oh, ow = orig.shape[:2]
    img, pad = _pad(orig)
    img_h, img_w = img.shape[:2]

    detections = detector.detect(img)
    t_det = time.perf_counter()

    lines: list[dict[str, Any]] = []
    if detections:
        resultobj: list[dict[int, list]] = [{0: []}, {i: [] for i in range(16)}]
        for det in detections:
            xmin, ymin, xmax, ymax = det["box"]
            if det["class_index"] == 0:
                resultobj[0][0].append([xmin, ymin, xmax, ymax])
            resultobj[1][det["class_index"]].append([xmin, ymin, xmax, ymax, det["confidence"]])
        xmlstr = convert_to_xml_string3(img_w, img_h, "image", CLASSES, resultobj,
                                        score_thr=0.3, min_bbox_size=5, use_block_ad=False)
        root = ET.fromstring("<OCRDATASET>" + xmlstr + "</OCRDATASET>")
        if root.findall(".//LINE"):
            eval_xml(root, logger=None)  # sets ORDER and sorts LINE elements in reading order
        line_elems = root.findall(".//LINE")
        crops, boxes = [], []
        for le in line_elems:
            x, y = max(int(le.get("X")), 0), max(int(le.get("Y")), 0)
            w, h = int(le.get("WIDTH")), int(le.get("HEIGHT"))
            crop = img[y : y + h, x : x + w, :]
            if crop.size == 0:
                continue
            try:
                conf = float(le.get("CONF"))
            except (TypeError, ValueError):
                conf = None
            crops.append(crop)
            boxes.append((x, y, w, h, conf))
        texts = list(_pool.map(recognizer.read, crops))
        for (x, y, w, h, conf), text in zip(boxes, texts):
            # map back to original (unpadded) image coordinates
            x0, y0 = max(x - pad, 0), max(y - pad, 0)
            x1, y1 = min(x + w - pad, ow), min(y + h - pad, oh)
            lines.append({
                "bbox": [x0, y0, x1 - x0, y1 - y0],  # x, y, width, height
                "vertical": h > w,
                "confidence": conf,
                "text": text or "",
                "dropped": _is_junk(text or ""),
            })
    elif max(oh, ow) >= 2 * min(oh, ow):
        # nothing detected but the input looks like a single text line: recognise it directly
        text = recognizer.read(orig) or ""
        lines.append({"bbox": [0, 0, ow, oh], "vertical": oh > ow, "confidence": None, "text": text,
                      "dropped": _is_junk(text)})
    t_end = time.perf_counter()
    return {
        "text": "\n".join(l["text"] for l in lines if not l["dropped"]),
        "lines": lines,
        "timing": {"detect_s": round(t_det - t0, 3), "recognize_s": round(t_end - t_det, 3),
                   "total_s": round(t_end - t0, 3)},
        "image_size": [ow, oh],
    }


@app.get("/health")
def health() -> dict[str, Any]:
    return {"status": "ok", "model": MODEL_NAME}


@app.get("/v1/models")
def models() -> dict[str, Any]:
    return {"object": "list", "data": [{"id": MODEL_NAME, "object": "model"}]}


@app.post("/v1/chat/completions")
def chat_completions(body: dict[str, Any]) -> dict[str, Any]:
    pil = _decode_image(_extract_image_url(body))
    with _lock:
        res = run_ocr(pil)
    text = res["text"]
    return {
        "id": f"kotenocr-{int(time.time() * 1000)}",
        "object": "chat.completion",
        "created": int(time.time()),
        "model": body.get("model") or MODEL_NAME,
        "choices": [{"index": 0, "message": {"role": "assistant", "content": text},
                     "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 0, "completion_tokens": len(text), "total_tokens": len(text)},
        "lines": res["lines"],
        "timing": res["timing"],
        "image_size": res["image_size"],
    }
