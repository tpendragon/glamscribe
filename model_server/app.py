"""Layout service: POST /layout -> regions in reading order (PP-DocLayoutV3)."""

from __future__ import annotations

import base64
import io
import logging
import os
from contextlib import asynccontextmanager
from typing import Literal

import httpx
from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.concurrency import run_in_threadpool
from PIL import Image, ImageOps, UnidentifiedImageError

from layout import DEFAULT_THRESHOLD, MODEL_NAME, LayoutModel, guess_direction, xycut_order

log = logging.getLogger("layout")
MAX_BYTES = int(os.environ.get("LAYOUT_MAX_BYTES", 50 * 1024 * 1024))
FETCH_TIMEOUT = float(os.environ.get("LAYOUT_FETCH_TIMEOUT", 30))
Image.MAX_IMAGE_PIXELS = int(os.environ.get("LAYOUT_MAX_PIXELS", 200_000_000))

state: dict = {}


@asynccontextmanager
async def lifespan(app: FastAPI):
    m = LayoutModel()
    m.warmup()
    log.warning("loaded %s on %s", m.model_id, m.device)
    state["model"] = m
    yield
    state.clear()


app = FastAPI(title="ocr_runner layout service", lifespan=lifespan)


@app.get("/health")
def health():
    m = state.get("model")
    if m is None:
        raise HTTPException(503, "model not loaded")
    return {"status": "ok", "model": MODEL_NAME, "weights": m.model_id, "device": m.device}


def _decode(data: bytes) -> Image.Image:
    if len(data) > MAX_BYTES:
        raise HTTPException(413, "image too large")
    try:
        img = Image.open(io.BytesIO(data))
        img = ImageOps.exif_transpose(img)  # coordinates refer to the upright image
        return img.convert("RGB")
    except (UnidentifiedImageError, OSError) as e:
        raise HTTPException(400, f"could not decode image: {e}")


async def _read_image(request: Request) -> Image.Image:
    ctype = request.headers.get("content-type", "")
    if ctype.startswith("multipart/form-data"):
        form = await request.form()
        f = form.get("image")
        if f is None or not hasattr(f, "read"):
            raise HTTPException(400, "multipart field 'image' (file) is required")
        return _decode(await f.read())
    if ctype.startswith("application/json"):
        body = await request.json()
        if body.get("image_base64"):
            return _decode(base64.b64decode(body["image_base64"]))
        url = body.get("url")
        if not url or not str(url).startswith(("http://", "https://")):
            raise HTTPException(400, "JSON body needs 'url' (http/https) or 'image_base64'")
        try:
            async with httpx.AsyncClient(follow_redirects=True, timeout=FETCH_TIMEOUT) as c:
                r = await c.get(url)
                r.raise_for_status()
        except httpx.HTTPError as e:
            raise HTTPException(502, f"failed to fetch url: {e}")
        return _decode(r.content)
    if ctype.startswith("image/"):
        return _decode(await request.body())
    raise HTTPException(415, "send multipart/form-data (field 'image'), application/json {'url'}, or image/* body")


_router = {"model": None}


def _get_router():
    if _router["model"] is None:
        from router_infer import Router
        _router["model"] = Router()
    return _router["model"]


@app.post("/route")
async def route(request: Request):
    """Page-type router: scripts, material, layout, has_text, orientation (see router/README.md)."""
    img = await _read_image(request)
    r = await run_in_threadpool(_get_router)
    return await run_in_threadpool(r.predict, img)


@app.post("/layout")
async def layout(
    request: Request,
    order: Literal["model", "xycut"] = Query("model", description="reading-order source"),
    direction: Literal["ltr", "rtl", "vertical_rtl", "auto"] = Query(
        "auto", description="script direction for order=xycut"),
    threshold: float = Query(DEFAULT_THRESHOLD, ge=0.05, le=0.99, description="min detection score"),
    polygons: bool = Query(False, description="include polygon outlines"),
):
    m: LayoutModel | None = state.get("model")
    if m is None:
        raise HTTPException(503, "model not loaded")
    img = await _read_image(request)
    regions, elapsed = await run_in_threadpool(m.detect, img, threshold)
    used_direction = None
    if order == "xycut":
        used_direction = guess_direction(regions) if direction == "auto" else direction
        regions = xycut_order(regions, used_direction)
    out = []
    for i, r in enumerate(regions):
        d = {
            "bbox": [round(v) for v in r.bbox],
            "label": r.label,
            "raw_label": r.raw_label,
            "score": round(r.score, 4),
            "order": i,
        }
        if polygons and r.polygon:
            d["polygon"] = r.polygon
        out.append(d)
    resp = {
        "width": img.width,
        "height": img.height,
        "model": MODEL_NAME,
        "device": m.device,
        "order_source": order,
        "elapsed_ms": round(elapsed, 1),
        "regions": out,
    }
    if used_direction:
        resp["direction"] = used_direction
    return resp
