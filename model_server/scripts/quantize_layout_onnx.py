"""Smaller variants of the PP-DocLayoutV3 ONNX for browser download.

    uv run --with onnxconverter-common==1.14.0 --with 'numpy<2' \
        python scripts/quantize_layout_onnx.py

  -> models/pp_doclayout_v3_fp16.onnx   (68 MB; what browsers use)
     models/layout_quant/pp_doclayout_v3_{int8_matmul,uint8_all}.onnx

fp16:        weights and math in float16, inputs/outputs unchanged (uint8 image
             in, float32 out). Same accuracy as fp32 on the eval pages.
int8_matmul: dynamic int8 weights for MatMul/Gemm only (113 MB; F1 0.984).
uint8_all:   dynamic uint8 for MatMul and Conv (36 MB; loses ~9% of text
             regions; not used).
Accuracy vs the fp32 graph: browser_worker/bench/bench_layout.mjs + score_layout.mjs.
"""
import os

import onnx
from onnxconverter_common import float16
from onnxruntime.quantization import QuantType, quantize_dynamic

SRC = "models/pp_doclayout_v3.onnx"
os.makedirs("models/layout_quant", exist_ok=True)

onnx.save(
    float16.convert_float_to_float16(onnx.load(SRC), keep_io_types=True),
    "models/pp_doclayout_v3_fp16.onnx",
)
quantize_dynamic(SRC, "models/layout_quant/pp_doclayout_v3_int8_matmul.onnx",
                 op_types_to_quantize=["MatMul", "Gemm"], weight_type=QuantType.QInt8)
quantize_dynamic(SRC, "models/layout_quant/pp_doclayout_v3_uint8_all.onnx",
                 op_types_to_quantize=["MatMul", "Gemm", "Conv"], weight_type=QuantType.QUInt8)
