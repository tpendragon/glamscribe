#
# Parts of this module are adapted from kraken 7.2 (Apache-2.0, Copyright
# Benjamin Kiessling): kraken/lib/vgsl/spred.py (VGSLSegmentationInference,
# vec_regions, vec_lines), kraken/lib/dataset/utils.py (ImageInputTransforms),
# kraken/lib/functional_im_transforms.py, kraken/models/ctc.py
# (CTCRecognitionInferenceMixin), kraken/lib/ctc_decoder.py (greedy_decoder),
# kraken/lib/codec.py (PytorchCodec.decode) and kraken/containers.py
# (BaselineOCRRecord.logical_order).
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express
# or implied. See the License for the specific language governing
# permissions and limitations under the License.
"""
Torch-free reimplementation of kraken 7.2's default page OCR pipeline:
blla baseline segmentation + a CTC line recogniser (PP-OCRv6), with the
neural nets supplied from outside (onnxruntime / onnxruntime-web).

Steppable API (so JS can run the async nets between python calls):

    x = prep_seg(img)                       # float32 1x3x1800xW
    heat = <run blla.onnx on x>              # float32 1x4xhxw logits
    lines = segment(img, heat, rtl)          # [{'baseline', 'boundary'}, ...]
    tensors = prep_lines(img, lines)         # [float32 3x96xWi | None, ...]
    logits = [<run rec onnx on t[None]>[0, :, 0, :] if t is not None else None ...]
    out = decode(logits, codec, rtl)         # {'lines': [...], 'text': ...}

Sync convenience: ocr_page(img, rtl, run_seg, run_rec, codec).
"""
import math
import time
from itertools import groupby
from types import SimpleNamespace
from typing import Callable, Optional, Sequence, Union

import numpy as np
import shapely.geometry as geom
from PIL import Image
from scipy.ndimage import gaussian_filter
from skimage.filters import sobel

from .bidi import get_display
from .segmentation import (calculate_polygonal_environment, extract_polygons,
                           is_in_region, polygonal_reading_order,
                           scale_polygonal_lines, scale_regions,
                           vectorize_lines, vectorize_regions)

__all__ = ['DEFAULT_SEG_META', 'load_codec', 'prep_seg', 'segment', 'prep_lines',
           'decode', 'recognise', 'ocr_page']

# contents of blla.json for kraken's default model
DEFAULT_SEG_META = {
    'input': [1, 3, 1800, 0],
    'class_mapping': {'aux': {'_start_separator': 0, '_end_separator': 1},
                      'baselines': {'default': 2},
                      'regions': {'text': 3}},
    'topline': False,
    'bounding_regions': None,
}

SEG_HEIGHT = 1800
REC_HEIGHT = 96
# RecognitionInferenceConfig.padding default
REC_PADDING = 16


ImageLike = Union[Image.Image, np.ndarray]


def _to_pil(im: ImageLike) -> Image.Image:
    if isinstance(im, Image.Image):
        return im if im.mode == 'RGB' else im.convert('RGB')
    a = np.asarray(im)
    if a.dtype != np.uint8:
        a = a.astype(np.uint8)
    if a.ndim == 2:
        return Image.fromarray(a, 'L').convert('RGB')
    if a.shape[2] == 4:
        a = a[..., :3]
    return Image.fromarray(np.ascontiguousarray(a), 'RGB')


def _fixed_resize(img: Image.Image, oh: int) -> Image.Image:
    # kraken.lib.functional_im_transforms._fixed_resize with size (oh, 0)
    w, h = img.size
    ow = int(w * oh / h)
    return img.resize((ow, oh), Image.Resampling.LANCZOS)


def _to_tensor_inverted(img: Image.Image) -> np.ndarray:
    # v2.PILToTensor -> v2.ToDtype(float32, scale=True) -> tensor_invert
    a = np.asarray(img, dtype=np.uint8)
    if a.ndim == 2:
        a = a[..., None]
    t = a.transpose(2, 0, 1).astype(np.float32) * np.float32(1.0 / 255)
    return t.max() - t


# --------------------------------------------------------------------------
# segmentation
# --------------------------------------------------------------------------
def prep_seg(im: ImageLike, height: int = SEG_HEIGHT) -> np.ndarray:
    """
    ImageInputTransforms(1, 1800, 0, 3, (0, 0, 0, 0), valid_norm=False):
    RGB, Lanczos resize to height 1800, scale to [0, 1], invert (max - x).

    Returns a float32 array of shape 1x3x1800xW for the blla net.
    """
    im = _to_pil(im)
    return _to_tensor_inverted(_fixed_resize(im, height))[None]


def _nearest_index(out_size: int, in_size: int) -> np.ndarray:
    # torch upsample_nearest (mode='nearest', no scale_factor):
    # src = min(floor(dst * (float)in/out), in - 1), computed in float32
    if out_size == in_size:
        return np.arange(out_size)
    if out_size == 2 * in_size:
        return np.arange(out_size) >> 1
    scale = np.float32(in_size) / np.float32(out_size)
    idx = np.floor(np.arange(out_size, dtype=np.float32) * scale).astype(np.int64)
    return np.minimum(idx, in_size - 1)


def heatmap_from_logits(logits: np.ndarray, out_shape: tuple) -> np.ndarray:
    """
    F.interpolate(o, size=out_shape) (nearest) followed by sigmoid. Returns a
    float32 CxHxW probability array. Sigmoid is applied before the (pure
    index) upsampling, which is equivalent and cheaper.
    """
    o = np.asarray(logits, dtype=np.float32)
    if o.ndim == 4:
        o = o[0]
    o = 1.0 / (1.0 + np.exp(-o))
    o = o.astype(np.float32, copy=False)
    ry = _nearest_index(out_shape[0], o.shape[1])
    rx = _nearest_index(out_shape[1], o.shape[2])
    return o[:, ry[:, None], rx[None, :]]


def _vec_regions(heatmap, cls_map, scale):
    regions = {}
    for region_type, idx in cls_map['regions'].items():
        regions[region_type] = [SimpleNamespace(boundary=x, type=region_type)
                                for x in scale_regions(vectorize_regions(heatmap[idx]), scale)]
    return regions


def _vec_lines(heatmap, cls_map, scale, text_direction, regions, scal_im, topline):
    st_sep = cls_map['aux']['_start_separator']
    end_sep = cls_map['aux']['_end_separator']
    baselines = []
    for bl_type, idx in cls_map['baselines'].items():
        baselines.extend([(bl_type, x) for x in vectorize_lines(heatmap[(st_sep, end_sep, idx), :, :],
                                                                text_direction=text_direction[:-3])])
    im_feats = gaussian_filter(sobel(scal_im), 0.5)
    lines = []
    reg_pols = [geom.Polygon(x) for x in regions]
    for bl_idx in range(len(baselines)):
        bl = baselines[bl_idx]
        bl_ls = geom.LineString(bl[1])
        suppl_obj = [x[1] for x in baselines[:bl_idx] + baselines[bl_idx + 1:]]
        for reg_idx, reg_pol in enumerate(reg_pols):
            if is_in_region(bl_ls, reg_pol):
                suppl_obj.append(regions[reg_idx])
        pol = calculate_polygonal_environment(baselines=[bl[1]],
                                              im_feats=im_feats,
                                              suppl_obj=suppl_obj,
                                              topline=topline,
                                              raise_on_error=False)
        if pol[0] is not None:
            lines.append((bl[0], bl[1], pol[0]))
    sc = scale_polygonal_lines([x[1:] for x in lines], scale)
    return [{'type': t, 'baseline': b, 'boundary': p}
            for (t, _, _), (b, p) in zip(lines, sc)]


def segment(im: ImageLike,
            heatmap_logits: np.ndarray,
            rtl: bool = False,
            seg_meta: Optional[dict] = None,
            return_regions: bool = False):
    """
    Turns the blla net output into baselines + boundary polygons in reading
    order, like SegmentationTaskModel.predict() with the default model and
    SegmentationInferenceConfig(text_direction='horizontal-rl' if rtl else
    'horizontal-lr').

    Args:
        im: page image (PIL or HxWx3 uint8 array), original resolution.
        heatmap_logits: blla output, shape 1x4xhxw (pre-sigmoid).
        rtl: right-to-left principal text direction (column order).
        seg_meta: blla.json contents (defaults to kraken's default model).

    Returns:
        list of {'baseline': [[x, y], ...], 'boundary': [[x, y], ...],
        'type': str, 'regions': [region index, ...]} in reading order;
        with return_regions=True a tuple (lines, regions) where regions is
        a list of {'type', 'boundary'}.
    """
    meta = seg_meta or DEFAULT_SEG_META
    cls_map = meta['class_mapping']
    text_direction = 'horizontal-rl' if rtl else 'horizontal-lr'
    pim = _to_pil(im)
    height = meta.get('input', [1, 3, SEG_HEIGHT, 0])[2]
    # kraken: res_tf (RGB + resize) -> convert('L'); input_padding is 0
    scal_im = np.array(_fixed_resize(pim, height).convert('L'))
    heatmap = heatmap_from_logits(heatmap_logits, scal_im.shape)
    scale = np.divide(pim.size, heatmap.shape[:0:-1])

    _regions = _vec_regions(heatmap, cls_map, scale)
    flat_regs = [r for regs in _regions.values() for r in regs]
    bounding = meta.get('bounding_regions')
    line_regs = scale_regions([r.boundary for r in flat_regs], 1 / scale)
    # (suppl_obj from bounding regions is computed by kraken but not used by vec_lines)
    lines = _vec_lines(heatmap, cls_map, scale, text_direction, line_regs, scal_im,
                       topline=bool(meta.get('topline', False)))

    shp_regs = [geom.Polygon(r.boundary) for r in flat_regs]
    for line in lines:
        ls = geom.LineString(line['baseline'])
        line['regions'] = [i for i, rp in enumerate(shp_regs) if is_in_region(ls, rp)]

    if lines:
        objs = [SimpleNamespace(baseline=ln['baseline']) for ln in lines]
        ro = polygonal_reading_order(lines=objs, regions=flat_regs,
                                     text_direction=text_direction[-2:])
        lines = [lines[i] for i in ro]
    if return_regions:
        return lines, [{'type': r.type, 'boundary': r.boundary} for r in flat_regs]
    return lines


# --------------------------------------------------------------------------
# recognition
# --------------------------------------------------------------------------
def _line_tensor(line_im: Image.Image, height: int, padding: int) -> Optional[np.ndarray]:
    # ImageInputTransforms(1, 96, 0, 3, (16, 0), valid_norm=False)
    im = line_im.convert('RGB')
    im = _fixed_resize(im, height)
    if padding:
        # v2.Pad((16, 0), fill=255): left/right 16, top/bottom 0
        a = np.asarray(im, dtype=np.uint8)
        a = np.pad(a, ((0, 0), (padding, padding), (0, 0)), constant_values=255)
        im = Image.fromarray(a, 'RGB')
    return _to_tensor_inverted(im)


def prep_lines(im: ImageLike,
               lines: Sequence[dict],
               height: int = REC_HEIGHT,
               padding: int = REC_PADDING) -> list:
    """
    Extracts (dewarps) each line from the page and applies the recognition
    input transforms. Returns one float32 3xHxW array per line, or None where
    kraken would emit an empty record (extraction failed, empty image,
    constant image).
    """
    pim = _to_pil(im)
    out = []
    for line in lines:
        seg = SimpleNamespace(type='baselines', text_direction='horizontal-lr',
                              lines=[SimpleNamespace(baseline=line['baseline'],
                                                     boundary=line['boundary'])])
        try:
            line_im, _ = next(extract_polygons(pim, seg))
        except ValueError:
            out.append(None)
            continue
        if line_im is None or 0 in line_im.size:
            out.append(None)
            continue
        try:
            t = _line_tensor(line_im, height, padding)
        except Exception:
            out.append(None)
            continue
        if t.max() == t.min():
            out.append(None)
            continue
        out.append(t)
    return out


def load_codec(codec: Union[dict, str]) -> dict:
    """
    Accepts the parsed <model>.codec.json (or its path) and returns a
    {label int: str} map. Label 0 is the CTC blank.
    """
    if isinstance(codec, str):
        import json
        with open(codec, encoding='utf-8') as fp:
            codec = json.load(fp)
    if 'l2c' in codec:
        codec = codec['l2c']
    return {int(k): v for k, v in codec.items()}


def _softmax(logits: np.ndarray, axis: int = 0) -> np.ndarray:
    x = logits - logits.max(axis=axis, keepdims=True)
    np.exp(x, out=x)
    x /= x.sum(axis=axis, keepdims=True)
    return x


def greedy_decode(logits: np.ndarray, l2c: dict, temperature: float = 1.0):
    """
    kraken.lib.ctc_decoder.greedy_decoder + PytorchCodec.decode for a single
    line. `logits` is CxT (pre-softmax; a 1xCx1xT/Cx1xT array is squeezed).

    Returns (text, [(char, start_frame, end_frame, confidence), ...]).
    """
    lg = np.asarray(logits, dtype=np.float32)
    if lg.ndim == 4:      # 1xCx1xT
        lg = lg[0, :, 0, :]
    elif lg.ndim == 3:    # Cx1xT or 1xCxT
        lg = lg[:, 0, :] if lg.shape[1] == 1 else lg[0]
    probs = _softmax(lg / temperature if temperature != 1.0 else lg.copy(), axis=0)
    labels = probs.argmax(axis=0)
    confs = probs[labels, np.arange(probs.shape[1])]
    out = []
    t = 0
    for label, group in groupby(labels.tolist()):
        n = len(list(group))
        if label != 0 and label in l2c:
            c = float(confs[t:t + n].max())
            for ch in l2c[label]:
                out.append((ch, t, t + n - 1, c))
        t += n
    return ''.join(x[0] for x in out), out


def logical_order(text: str, rtl: bool) -> str:
    """
    BaselineOCRRecord.logical_order(base_dir): the raw network output is
    treated as display order and run through the (vendored) UAX #9 BiDi
    algorithm with paragraph direction 'R' for rtl, 'L' otherwise.
    """
    return get_display(text, base_dir='R' if rtl else 'L')


def decode(logits_list: Sequence[Optional[np.ndarray]],
           codec: Union[dict, str],
           rtl: bool = False,
           lines: Optional[Sequence[dict]] = None) -> dict:
    """
    Greedy CTC decoding of per-line logits (each CxT pre-softmax, or None for
    lines without an input tensor) + BiDi logical ordering.

    Returns {'lines': [{'raw', 'text', 'confidences', ...line geometry}],
             'text': '\n'.join(logical lines), 'raw_text': ...}.
    """
    l2c = codec if isinstance(codec, dict) and all(isinstance(k, int) for k in codec) else load_codec(codec)
    out_lines = []
    for i, lg in enumerate(logits_list):
        if lg is None:
            raw, recs = '', []
        else:
            raw, recs = greedy_decode(lg, l2c)
        rec = {'raw': raw, 'text': logical_order(raw, rtl) if raw else '',
               'confidences': [r[3] for r in recs]}
        if lines is not None:
            rec['baseline'] = lines[i]['baseline']
            rec['boundary'] = lines[i]['boundary']
        out_lines.append(rec)
    return {'lines': out_lines,
            'text': '\n'.join(r['text'] for r in out_lines),
            'raw_text': '\n'.join(r['raw'] for r in out_lines)}


def recognise(im: ImageLike,
              lines: Sequence[dict],
              run_rec: Callable[[np.ndarray], np.ndarray],
              codec: Union[dict, str],
              rtl: bool = False,
              timings: Optional[dict] = None) -> dict:
    """
    prep_lines + run_rec (one line per call, batch size 1 like kraken's
    default) + decode. run_rec takes a 1x3x96xW float32 array and returns
    logits 1xCx1xT (or 1xCxT).
    """
    t0 = time.perf_counter()
    tensors = prep_lines(im, lines)
    t1 = time.perf_counter()
    logits = []
    for t in tensors:
        if t is None:
            logits.append(None)
            continue
        o = np.asarray(run_rec(t[None]))
        logits.append(o.reshape(o.shape[1], -1))
    t2 = time.perf_counter()
    res = decode(logits, codec, rtl, lines=lines)
    t3 = time.perf_counter()
    if timings is not None:
        timings.update(rec_prep=t1 - t0, rec_net=t2 - t1, rec_decode=t3 - t2)
    return res


def ocr_page(im: ImageLike,
             rtl: bool,
             run_seg: Callable[[np.ndarray], np.ndarray],
             run_rec: Callable[[np.ndarray], np.ndarray],
             codec: Union[dict, str],
             seg_meta: Optional[dict] = None,
             timings: Optional[dict] = None) -> dict:
    """
    Full page: prep_seg -> run_seg -> segment -> recognise.

    Returns {'lines': [{'text', 'raw', 'baseline', 'boundary', 'confidences'}],
             'text': '\n'.join(logical-order lines), 'raw_text': ...}
    """
    pim = _to_pil(im)
    t = {} if timings is None else timings
    t0 = time.perf_counter()
    x = prep_seg(pim)
    t1 = time.perf_counter()
    heat = np.asarray(run_seg(x))
    t2 = time.perf_counter()
    lines = segment(pim, heat, rtl, seg_meta=seg_meta)
    t3 = time.perf_counter()
    t.update(seg_prep=t1 - t0, seg_net=t2 - t1, seg_post=t3 - t2)
    return recognise(pim, lines, run_rec, codec, rtl, timings=t)
