"""docpipe_server: OpenAI-compatible page-parsing service wrapping MinerU and Docling.

One file, two processes. MinerU and Docling live in separate uv projects (mineru/, docling/)
because their pinned dependency trees conflict (transformers, mlx-vlm). Each process imports
only its own engine, selected by DOCPIPE_ENGINE=mineru|docling:

  mineru  -> port 8772, models: mineru-vlm
  docling -> port 8773, models: docling-standard, docling-granite

POST /v1/chat/completions takes an OpenAI chat request whose last user message carries one
image as a base64 data URL in an `image_url` part. Prompt text is ignored. The response adds a
non-standard `blocks` array with pixel bboxes in the submitted image's coordinates.
"""

from __future__ import annotations

import base64
import html
import io
import os
import platform
import re
import sys
import tempfile
import threading
import time
import uuid
from typing import Any

from fastapi import FastAPI, HTTPException
from fastapi.concurrency import run_in_threadpool
from PIL import Image, ImageOps

ENGINE = os.environ.get("DOCPIPE_ENGINE", "mineru").strip().lower()
# Apple Silicon -> MLX / Apple Vision; elsewhere (Docker/Linux) -> transformers / RapidOCR.
IS_APPLE = sys.platform == "darwin" and platform.machine() == "arm64"
MODELS_BY_ENGINE = {
    "mineru": ["mineru-vlm"],
    "docling": ["docling-standard", "docling-granite"],
}
PORT_BY_ENGINE = {"mineru": 8772, "docling": 8773}
if ENGINE not in MODELS_BY_ENGINE:
    raise SystemExit(f"DOCPIPE_ENGINE must be one of {list(MODELS_BY_ENGINE)}, got {ENGINE!r}")

# MLX / torch-MPS are not safe for concurrent use from several threads: serialize inference.
_LOCK = threading.Lock()


# ---------------------------------------------------------------------------
# Text cleanup
# ---------------------------------------------------------------------------
_MD_IMAGE = re.compile(r"!\[[^\]]*\]\([^)]*\)")
_MD_LINK = re.compile(r"\[([^\]]*)\]\([^)]*\)")
_TABLE_ROW_END = re.compile(r"(?i)</tr\s*>")
_TABLE_CELL_END = re.compile(r"(?i)</t[dh]\s*>")
_BR = re.compile(r"(?i)<br\s*/?>")
_TAG = re.compile(r"<[^>]+>")
# Degenerate decoding loops ("ческ ческ ческ ..."): a 2-60 char unit repeated 8+ times in a row
# is collapsed to two copies. Single-char runs (dot leaders, rules) are left alone.
_LOOP = re.compile(r"(.{2,60}?)\1{7,}", re.DOTALL)


def clean_text(text: str | None) -> str:
    """Plain text: drop markdown image links, keep link text, flatten HTML (tables -> rows)."""
    if not text:
        return ""
    t = _MD_IMAGE.sub("", text)
    t = _MD_LINK.sub(r"\1", t)
    t = _BR.sub("\n", t)
    t = _TABLE_ROW_END.sub("\n", t)
    t = _TABLE_CELL_END.sub(" ", t)
    t = _TAG.sub("", t)
    t = html.unescape(t)
    t = _LOOP.sub(r"\1\1", t)
    lines = [re.sub(r"[ \t]+", " ", ln).strip() for ln in t.splitlines()]
    return "\n".join(ln for ln in lines if ln)


def clamp_bbox(b: list[float], w: int, h: int) -> list[int]:
    x1, y1, x2, y2 = b
    x1, x2 = sorted((x1, x2))
    y1, y2 = sorted((y1, y2))
    return [
        int(round(max(0, min(w, x1)))),
        int(round(max(0, min(h, y1)))),
        int(round(max(0, min(w, x2)))),
        int(round(max(0, min(h, y2)))),
    ]


# ---------------------------------------------------------------------------
# MinerU (MinerU2.5-Pro VLM via mineru-vl-utils "mlx-engine")
# ---------------------------------------------------------------------------
class MinerUEngine:
    REPO = os.environ.get("MINERU_VLM_REPO", "opendatalab/MinerU2.5-Pro-2605-1.2B")
    # Layout-only blocks with no text payload.
    SKIP_TYPES = {"image", "chart", "image_block", "list", "equation_block"}

    def __init__(self) -> None:
        self.client = None

    def load(self, model: str) -> None:
        if self.client is not None:
            return
        from huggingface_hub import snapshot_download
        from mineru_vl_utils import MinerUClient

        backend = os.environ.get("MINERU_BACKEND", "mlx-engine" if IS_APPLE else "transformers")
        path = snapshot_download(self.REPO)
        sampling = None
        if backend == "mlx-engine":
            # The mlx client ignores no_repeat_ngram_size, and MinerU2.5 falls into repetition
            # loops on dense Cyrillic / Arabic pages (17k chars, 200 s/page). A mild repetition
            # penalty (what MinerU uses for lmdeploy) plus a token cap per block bounds that.
            from dataclasses import replace

            from mineru_vl_utils.mineru_client import DEFAULT_SAMPLING_PARAMS

            rp = float(os.environ.get("MINERU_REPETITION_PENALTY", "1.05"))
            cap = int(os.environ.get("MINERU_MAX_BLOCK_TOKENS", "2048"))
            sampling = {
                k: (v if k == "[layout]" else replace(v, repetition_penalty=rp, max_new_tokens=cap))
                for k, v in DEFAULT_SAMPLING_PARAMS.items()
            }
        self.client = MinerUClient(
            backend=backend, model_path=path, use_tqdm=False, debug=False, sampling_params=sampling
        )

    def ready(self) -> bool:
        return self.client is not None

    def run(self, model: str, img: Image.Image) -> list[dict[str, Any]]:
        self.load(model)
        w, h = img.size
        result = self.client.two_step_extract(img)
        blocks = []
        for b in result:  # ExtractResult is a list of ContentBlock
            if b.get("type") in self.SKIP_TYPES:
                continue
            text = clean_text(b.get("content"))
            if not text:
                continue
            x1, y1, x2, y2 = b["bbox"]  # normalized [0,1]
            blocks.append(
                {"bbox": clamp_bbox([x1 * w, y1 * h, x2 * w, y2 * h], w, h), "label": b["type"], "text": text}
            )
        return blocks


# ---------------------------------------------------------------------------
# Docling (standard: layout model + Apple Vision OCR; granite: granite-docling-258M MLX)
# ---------------------------------------------------------------------------
class DoclingEngine:
    def __init__(self) -> None:
        self.converters: dict[str, Any] = {}

    def _build(self, model: str):
        from docling.datamodel import vlm_model_specs
        from docling.datamodel.base_models import InputFormat
        from docling.datamodel.pipeline_options import (
            OcrMacOptions,
            PdfPipelineOptions,
            RapidOcrOptions,
            VlmPipelineOptions,
        )
        from docling.document_converter import DocumentConverter, ImageFormatOption

        if model == "docling-standard":
            # lang=[] lets Apple Vision auto-detect the language (needed for ja/ru/ar pages).
            ocr = os.environ.get("DOCLING_OCR", "ocrmac" if IS_APPLE else "rapidocr")
            ocr_options = (
                OcrMacOptions(lang=[], force_full_page_ocr=True)
                if ocr == "ocrmac"
                else RapidOcrOptions(force_full_page_ocr=True)
            )
            po = PdfPipelineOptions(
                do_ocr=True,
                ocr_options=ocr_options,
                do_table_structure=True,
            )
            return DocumentConverter(format_options={InputFormat.IMAGE: ImageFormatOption(pipeline_options=po)})
        if model == "docling-granite":
            from docling.pipeline.vlm_pipeline import VlmPipeline

            po = VlmPipelineOptions(vlm_options=(
                    vlm_model_specs.GRANITEDOCLING_MLX if IS_APPLE else vlm_model_specs.GRANITEDOCLING_TRANSFORMERS
                )
            )
            return DocumentConverter(
                format_options={InputFormat.IMAGE: ImageFormatOption(pipeline_cls=VlmPipeline, pipeline_options=po)}
            )
        raise ValueError(model)

    def load(self, model: str) -> None:
        if model not in self.converters:
            self.converters[model] = self._build(model)

    def ready(self) -> bool:
        return bool(self.converters)

    def run(self, model: str, img: Image.Image) -> list[dict[str, Any]]:
        from docling_core.types.doc import CoordOrigin, TableItem

        self.load(model)
        w, h = img.size
        with tempfile.TemporaryDirectory() as td:
            path = os.path.join(td, "page.png")
            img.save(path)
            doc = self.converters[model].convert(path).document
        page = doc.pages.get(1) if doc.pages else None
        pw, ph = (page.size.width, page.size.height) if page else (w, h)
        sx, sy = w / pw, h / ph
        blocks = []
        for item, _level in doc.iterate_items():
            if isinstance(item, TableItem):
                rows = item.data.grid if item.data else []
                text = "\n".join(" ".join(c.text for c in row if c.text) for row in rows)
            else:
                text = getattr(item, "text", "") or ""
            text = clean_text(text)
            if not text:
                continue
            bbox = None
            if item.prov:
                bb = item.prov[0].bbox
                if bb.coord_origin != CoordOrigin.TOPLEFT:
                    bb = bb.to_top_left_origin(page_height=ph)
                bbox = clamp_bbox([bb.l * sx, bb.t * sy, bb.r * sx, bb.b * sy], w, h)
            label = getattr(item.label, "value", str(item.label))
            blocks.append({"bbox": bbox, "label": label, "text": text})
        return blocks


ENGINE_IMPL = MinerUEngine() if ENGINE == "mineru" else DoclingEngine()


# ---------------------------------------------------------------------------
# HTTP layer
# ---------------------------------------------------------------------------
app = FastAPI(title=f"docpipe_server ({ENGINE})")


def _extract_image(body: dict[str, Any]) -> Image.Image:
    url = None
    for msg in reversed(body.get("messages") or []):
        content = msg.get("content")
        if isinstance(content, list):
            for part in content:
                if isinstance(part, dict) and part.get("type") == "image_url":
                    iu = part.get("image_url")
                    url = iu.get("url") if isinstance(iu, dict) else iu
                    break
        if url:
            break
    if not url:
        raise HTTPException(400, "no image_url content part found")
    if not url.startswith("data:"):
        raise HTTPException(400, "image_url must be a base64 data URL")
    try:
        data = base64.b64decode(url.split(",", 1)[1])
        img = Image.open(io.BytesIO(data))
        img = ImageOps.exif_transpose(img)
        return img.convert("RGB")
    except Exception as e:  # noqa: BLE001
        raise HTTPException(400, f"could not decode image: {e}") from e


@app.get("/health")
def health() -> dict[str, Any]:
    return {
        "status": "ok",
        "engine": ENGINE,
        "models": MODELS_BY_ENGINE[ENGINE],
        "model_ready": ENGINE_IMPL.ready(),
    }


@app.get("/v1/models")
def models() -> dict[str, Any]:
    return {"object": "list", "data": [{"id": m, "object": "model"} for m in MODELS_BY_ENGINE[ENGINE]]}


@app.post("/v1/chat/completions")
async def chat(body: dict[str, Any]) -> dict[str, Any]:
    model = body.get("model") or MODELS_BY_ENGINE[ENGINE][0]
    if model not in MODELS_BY_ENGINE[ENGINE]:
        other = next((e for e, ms in MODELS_BY_ENGINE.items() if model in ms), None)
        hint = f" (served by the {other} process on port {PORT_BY_ENGINE[other]})" if other else ""
        raise HTTPException(400, f"model {model!r} not served here; available: {MODELS_BY_ENGINE[ENGINE]}{hint}")
    img = _extract_image(body)

    def work():
        with _LOCK:
            t0 = time.time()
            blocks = ENGINE_IMPL.run(model, img)
            return blocks, time.time() - t0

    blocks, elapsed = await run_in_threadpool(work)
    text = "\n\n".join(b["text"] for b in blocks)
    return {
        "id": f"chatcmpl-{uuid.uuid4().hex[:24]}",
        "object": "chat.completion",
        "created": int(time.time()),
        "model": model,
        "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
        # These engines expose no token counts; this is a rough estimate (chars / 4).
        "usage": {"prompt_tokens": 0, "completion_tokens": max(1, len(text) // 4), "total_tokens": max(1, len(text) // 4)},
        "blocks": blocks,
        "timing": {"seconds": round(elapsed, 3), "image_size": list(img.size)},
    }


if __name__ == "__main__":
    import uvicorn

    if os.environ.get("DOCPIPE_PRELOAD", "1") == "1":
        ENGINE_IMPL.load(MODELS_BY_ENGINE[ENGINE][0])
    uvicorn.run(
        app,
        host=os.environ.get("HOST", "127.0.0.1"),
        port=int(os.environ.get("PORT", PORT_BY_ENGINE[ENGINE])),
    )
