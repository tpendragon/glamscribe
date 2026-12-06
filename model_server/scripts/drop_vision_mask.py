"""Drop the cross-image attention mask from Chandra 2's ONNX image encoder.

    python drop_vision_mask.py <vision_encoder_q4.onnx> <out.onnx>

The exported encoder builds a [patches, patches] attention bias (0 within an
image, -10000 across images) and passes it to every MultiHeadAttention node.
A volunteer's read sends one image a call, so the bias is all zeros, yet
it costs an n^2 tensor (~400 MB at 2.6 MP) and keeps ONNX Runtime's WebGPU
attention off its fused path. Without it the encoder runs in about a third
of the time with the same output (browser bench 2026-12-06: 7 eval pages
at 2.6 MP, identical readings, 997 s -> 744 s in all).

Only the graph changes: the weights stay in the same external data file
(vision_encoder_q4.onnx_data), so the output goes next to it. The result
must not be given more than one image a call.
"""

import sys

import onnx


def drop_mask(src, dst):
    model = onnx.load(src, load_external_data=False)
    graph = model.graph
    dropped = 0
    for node in graph.node:
        # MultiHeadAttention inputs: query, key, value, bias,
        # key_padding_mask, attention_bias, past_key, past_value
        if node.op_type == "MultiHeadAttention" and len(node.input) > 5 and node.input[5]:
            node.input[5] = ""
            dropped += 1
    # the mask's subgraph now feeds nothing
    while True:
        used = {i for n in graph.node for i in n.input} | {o.name for o in graph.output}
        dead = [n for n in graph.node if not any(o in used for o in n.output)]
        if not dead:
            break
        for n in dead:
            graph.node.remove(n)
    onnx.save(model, dst)
    return dropped


if __name__ == "__main__":
    n = drop_mask(sys.argv[1], sys.argv[2])
    print(f"dropped the attention bias from {n} attention nodes")
