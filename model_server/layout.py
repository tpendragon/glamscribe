"""PP-DocLayoutV3 layout detection + reading-order utilities.

Runs the HuggingFace transformers port of PP-DocLayoutV3
(PaddlePaddle/PP-DocLayoutV3_safetensors) with PyTorch on CPU / MPS / CUDA.
"""

from __future__ import annotations

import os
import threading
import time
from dataclasses import dataclass, field

import numpy as np
import torch
from PIL import Image
from transformers import AutoImageProcessor, AutoModelForObjectDetection

MODEL_ID = os.environ.get("LAYOUT_MODEL", "PaddlePaddle/PP-DocLayoutV3_safetensors")
MODEL_NAME = "PP-DocLayoutV3"

# The HF config's id2label collapses several classes (e.g. vertical_text -> text,
# header_image -> header). This is the original PaddleX label_list (inference.yml),
# index-aligned with the model's 25 logits.
RAW_LABELS = [
    "abstract", "algorithm", "aside_text", "chart", "content", "display_formula",
    "doc_title", "figure_title", "footer", "footer_image", "footnote",
    "formula_number", "header", "header_image", "image", "inline_formula",
    "number", "paragraph_title", "reference", "reference_content", "seal",
    "table", "text", "vertical_text", "vision_footnote",
]

# Normalised, pipeline-facing label set.
LABEL_MAP = {
    "abstract": "text",
    "algorithm": "algorithm",
    "aside_text": "aside_text",       # marginalia / side notes
    "chart": "chart",
    "content": "toc",                 # table of contents
    "display_formula": "formula",
    "inline_formula": "formula",
    "doc_title": "title",
    "paragraph_title": "heading",
    "figure_title": "caption",
    "footer": "footer",
    "footer_image": "footer",
    "header": "header",
    "header_image": "header",
    "footnote": "footnote",
    "vision_footnote": "footnote",
    "formula_number": "formula_number",
    "image": "image",
    "number": "page_number",
    "reference": "reference",
    "reference_content": "reference",
    "seal": "seal",
    "table": "table",
    "text": "text",
    "vertical_text": "vertical_text",
}

HEAD_LABELS = ("header",)
TAIL_LABELS = ("aside_text", "footnote", "footer", "page_number")

DEFAULT_THRESHOLD = float(os.environ.get("LAYOUT_THRESHOLD", 0.3))

DIRECTIONS = ("ltr", "rtl", "vertical_rtl", "auto")


def pick_device() -> str:
    want = os.environ.get("LAYOUT_DEVICE", "auto").lower()
    if want != "auto":
        return want
    if torch.cuda.is_available():
        return "cuda"
    if torch.backends.mps.is_available():
        return "mps"
    return "cpu"


@dataclass
class Region:
    bbox: list[float]
    raw_label: str
    score: float
    polygon: list[list[int]] | None = None
    label: str = field(init=False)

    def __post_init__(self):
        self.label = LABEL_MAP.get(self.raw_label, self.raw_label)


class LayoutModel:
    def __init__(self, model_id: str = MODEL_ID, device: str | None = None):
        self.device = device or pick_device()
        self.model_id = model_id
        self.processor = AutoImageProcessor.from_pretrained(model_id)
        self.model = AutoModelForObjectDetection.from_pretrained(model_id).eval().to(self.device)
        n = self.model.config.num_labels
        self.labels = RAW_LABELS if n == len(RAW_LABELS) else [self.model.config.id2label[i] for i in range(n)]
        self._lock = threading.Lock()  # one forward pass at a time (MPS/torch not re-entrant-friendly)

    def warmup(self):
        self.detect(Image.new("RGB", (640, 800), "white"))

    @torch.inference_mode()
    def detect(self, image: Image.Image, threshold: float = DEFAULT_THRESHOLD) -> tuple[list[Region], float]:
        """Return regions in the model's predicted reading order, plus elapsed ms."""
        t0 = time.perf_counter()
        w, h = image.size
        inputs = self.processor(images=image, return_tensors="pt").to(self.device)
        with self._lock:
            outputs = self.model(**inputs)
            res = self.processor.post_process_object_detection(
                outputs, threshold=threshold, target_sizes=[(h, w)]
            )[0]
        regions: list[Region] = []
        polys = res.get("polygon_points") or [None] * len(res["scores"])
        for score, lab, box, poly in zip(res["scores"].tolist(), res["labels"].tolist(),
                                         res["boxes"].tolist(), polys):
            x1, y1, x2, y2 = box
            x1, x2 = max(0.0, min(x1, w)), max(0.0, min(x2, w))
            y1, y2 = max(0.0, min(y1, h)), max(0.0, min(y2, h))
            if x2 - x1 < 2 or y2 - y1 < 2:
                continue
            p = None
            if poly is not None and len(poly) >= 3:
                p = [[int(min(max(px, 0), w)), int(min(max(py, 0), h))] for px, py in np.asarray(poly).tolist()]
            regions.append(Region([x1, y1, x2, y2], self.labels[lab], float(score), p))
        regions = dedupe(regions, w, h)
        return regions, (time.perf_counter() - t0) * 1000


# --------------------------------------------------------------------------- utils

def iou(a, b) -> float:
    ix = max(0.0, min(a[2], b[2]) - max(a[0], b[0]))
    iy = max(0.0, min(a[3], b[3]) - max(a[1], b[1]))
    inter = ix * iy
    if inter <= 0:
        return 0.0
    ua = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - inter
    return inter / ua


def _io_min(a, b) -> float:
    """Intersection over the smaller box's area (1.0 = one box inside the other)."""
    ix = max(0.0, min(a[2], b[2]) - max(a[0], b[0]))
    iy = max(0.0, min(a[3], b[3]) - max(a[1], b[1]))
    amin = min((a[2] - a[0]) * (a[3] - a[1]), (b[2] - b[0]) * (b[3] - b[1]))
    return (ix * iy) / amin if amin > 0 else 0.0


def dedupe(regions: list[Region], width: int, height: int, iou_thr: float = 0.7,
           contain_thr: float = 0.8, page_conf: float = 0.5) -> list[Region]:
    """Greedy NMS tuned for DETR layout output, preserving the model's reading
    order among survivors.

    * The HF post-processor takes top-k over (query x class), so one query can be
      emitted twice with different labels -> drop cross-label boxes with IoU > iou_thr.
    * At low thresholds the model proposes alternative groupings (one block vs. its
      individual columns) -> drop a same-label box that mostly contains / is
      contained in a higher-scoring one.
    * Drop low-confidence boxes covering most of the page (typical false
      'table'/'image' on blank or faint pages).
    """
    page = float(width * height)
    cand = [i for i, r in enumerate(regions)
            if not (r.score < page_conf and
                    (r.bbox[2] - r.bbox[0]) * (r.bbox[3] - r.bbox[1]) > 0.8 * page)]
    kept: list[int] = []
    for i in sorted(cand, key=lambda k: -regions[k].score):
        a = regions[i]
        if all(iou(a.bbox, regions[k].bbox) <= iou_thr and
               not (a.raw_label == regions[k].raw_label and _io_min(a.bbox, regions[k].bbox) > contain_thr)
               for k in kept):
            kept.append(i)
    return [regions[i] for i in sorted(kept)]


def guess_direction(regions: list[Region]) -> str:
    """'auto': vertical_rtl if vertical text dominates the text area, else ltr.
    (RTL scripts like Arabic can't be detected from geometry alone; pass direction=rtl.)"""
    def area(r):
        return (r.bbox[2] - r.bbox[0]) * (r.bbox[3] - r.bbox[1])
    vert = sum(area(r) for r in regions if r.raw_label == "vertical_text")
    horiz = sum(area(r) for r in regions if r.label in ("text", "heading", "title"))
    return "vertical_rtl" if vert > horiz else "ltr"


# --------------------------------------------------------------- XY-cut ordering

def _gaps(intervals: list[tuple[float, float]], lo: float, hi: float, min_gap: float):
    """Find empty gaps in the union of 1-D intervals. Returns [(gap_start, gap_end)]."""
    ivs = sorted(intervals)
    gaps = []
    cur_end = ivs[0][1]
    for s, e in ivs[1:]:
        if s - cur_end >= min_gap:
            gaps.append((cur_end, s))
        cur_end = max(cur_end, e)
    return gaps


def xycut_order(regions: list[Region], direction: str = "ltr") -> list[Region]:
    """Recursive XY-cut reading order.

    At each node, find whitespace gaps in the horizontal (y) and vertical (x)
    projections. Cut along the axis with the widest gap (ties: y-first for
    horizontal scripts, x-first for vertical ones). Bands produced by a y-cut are
    read top-to-bottom; columns produced by an x-cut are read left-to-right for
    'ltr' and right-to-left for 'rtl' / 'vertical_rtl'.
    Boxes are shrunk slightly before projecting so marginal overlaps between
    neighbouring detections don't block a cut.
    """
    if direction == "auto":
        direction = guess_direction(regions)
    if direction not in ("ltr", "rtl", "vertical_rtl"):
        raise ValueError(f"unknown direction {direction!r}")
    x_rev = direction in ("rtl", "vertical_rtl")
    prefer_x = direction == "vertical_rtl"

    def shrunk(r: Region):
        x1, y1, x2, y2 = r.bbox
        dx, dy = (x2 - x1) * 0.04, (y2 - y1) * 0.04
        return x1 + dx, y1 + dy, x2 - dx, y2 - dy

    boxes = {id(r): shrunk(r) for r in regions}

    def fallback(items: list[Region]) -> list[Region]:
        # No clean cut: group into lines/columns with tolerance, then sort.
        if prefer_x:
            return sorted(items, key=lambda r: (-(boxes[id(r)][0] + boxes[id(r)][2]) / 2, boxes[id(r)][1]))
        med_h = float(np.median([boxes[id(r)][3] - boxes[id(r)][1] for r in items])) or 1.0
        def key(r):
            b = boxes[id(r)]
            row = round(b[1] / (med_h * 0.5))
            return (row, -b[2] if x_rev else b[0])
        return sorted(items, key=key)

    def rec(items: list[Region], depth: int = 0) -> list[Region]:
        if len(items) <= 1 or depth > 64:
            return list(items)
        bx = [boxes[id(r)] for r in items]
        ys = _gaps([(b[1], b[3]) for b in bx], 0, 0, min_gap=1.0)
        xs = _gaps([(b[0], b[2]) for b in bx], 0, 0, min_gap=1.0)
        if not ys and not xs:
            return fallback(items)
        best_y = max((e - s for s, e in ys), default=-1)
        best_x = max((e - s for s, e in xs), default=-1)
        if best_x > best_y or (best_x == best_y and prefer_x):
            axis, gaps = 0, xs
        else:
            axis, gaps = 1, ys
        cuts = [(s + e) / 2 for s, e in gaps]
        groups: list[list[Region]] = [[] for _ in range(len(cuts) + 1)]
        for r in items:
            b = boxes[id(r)]
            c = (b[axis] + b[axis + 2]) / 2
            k = sum(1 for cut in cuts if c > cut)
            groups[k].append(r)
        if axis == 0 and x_rev:
            groups.reverse()
        out: list[Region] = []
        for g in groups:
            out.extend(rec(g, depth + 1))
        return out

    head = [r for r in regions if r.label in HEAD_LABELS]
    tail = [r for r in regions if r.label in TAIL_LABELS]
    body = [r for r in regions if r.label not in HEAD_LABELS and r.label not in TAIL_LABELS]
    # Page furniture goes around the body (as PaddleX does): headers first,
    # then the body, then marginalia / footnotes / footers / page numbers.
    tail.sort(key=lambda r: TAIL_LABELS.index(r.label))
    out = rec(head)
    out += rec(body)
    for lab in TAIL_LABELS:
        out += rec([r for r in tail if r.label == lab])
    return out
