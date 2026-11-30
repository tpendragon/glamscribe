"""Make a decoder return logits for the last position only.

Usage
-----
    python scripts/last_token_logits.py DECODER.onnx [OUT.onnx]

The onnx-community style ``decoder_model_merged*.onnx`` graphs (Qwen3.5,
LightOnOCR-3, Chandra 2 ...) return ``logits`` as ``[batch, seq, vocab]``.
During prefill ``seq`` is the whole prompt -- for a page image ~1,600-3,000
tokens -- so with a 248k vocabulary the tensor is 1.6-3 GB of fp32. The
browser has to download it from the GPU in one buffer, and WebGPU refuses
mappings that large ("Failed to download data from buffer"), which is what
capped browser Chandra at ~1.2 MP. ``generate`` only ever reads
``logits[:, -1, :]`` (greedy decoding), so this inserts
``Slice(hidden, starts=-1, axes=1)`` in front of ``lm_head``: the output
becomes ``[batch, 1, vocab]``, the 2560 x 248k lm_head matmul runs on one
row instead of thousands, and the weights are untouched. Every initializer
keeps its external-data reference, so the ``.onnx_data`` files are reused
as they are; only the small .onnx proto is rewritten (in place by default).

Running it twice is a no-op.
"""

import sys

import numpy as np
import onnx
from onnx import helper, numpy_helper

SLICE = "/lm_head/LastTokenSlice"


def patch(model: onnx.ModelProto) -> bool:
    g = model.graph
    if any(n.name == SLICE for n in g.node):
        return False
    lm = [n for n in g.node if n.name.startswith("/lm_head/")]
    if len(lm) != 1:
        sys.exit(f"expected one top-level /lm_head/ node, found {[n.name for n in lm]}")
    lm = lm[0]
    for name, val in [("ll_starts", -1), ("ll_ends", 2**62), ("ll_axes", 1)]:
        g.initializer.append(numpy_helper.from_array(np.array([val], dtype=np.int64), name))
    sliced = "/lm_head/last_token"
    node = helper.make_node(
        "Slice", [lm.input[0], "ll_starts", "ll_ends", "ll_axes"], [sliced], name=SLICE
    )
    g.node.insert(list(g.node).index(lm), node)
    lm.input[0] = sliced
    (logits,) = [o for o in g.output if o.name == "logits"]
    dim = logits.type.tensor_type.shape.dim[1]
    dim.ClearField("dim_param")
    dim.dim_value = 1
    return True


def main() -> None:
    src = sys.argv[1]
    out = sys.argv[2] if len(sys.argv) > 2 else src
    model = onnx.load(src, load_external_data=False)
    if not patch(model):
        print(f"{src}: already returns last-token logits")
        return
    onnx.save(model, out + ".tmp")
    import os

    os.replace(out + ".tmp", out)
    print(f"{out}: logits now [batch, 1, vocab]")


if __name__ == "__main__":
    main()
