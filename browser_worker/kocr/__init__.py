"""
kocr: torch-free port of kraken 7.2's default page OCR pipeline (blla
segmentation + CTC recognition) for numpy/scipy/scikit-image/shapely/Pillow,
e.g. under Pyodide. Neural networks are supplied by the caller (ONNX).

Contains code vendored from kraken (https://github.com/mittagessen/kraken),
Apache-2.0, Copyright Benjamin Kiessling. See README.md.
"""
from .pipeline import (DEFAULT_SEG_META, decode, greedy_decode, load_codec,
                       logical_order, ocr_page, prep_lines, prep_seg,
                       recognise, segment, heatmap_from_logits)

__all__ = ['DEFAULT_SEG_META', 'decode', 'greedy_decode', 'load_codec',
           'logical_order', 'ocr_page', 'prep_lines', 'prep_seg', 'recognise',
           'segment', 'heatmap_from_logits']
