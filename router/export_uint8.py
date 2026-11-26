"""Wrap router.onnx so it takes a letterboxed uint8 image (NHWC, 512x512x3)
and does /255, mean/std normalization and HWC->CHW inside the graph.

Callers (Elixir via Ortex, a browser via onnxruntime-web) then only need to
decode, resize and letterbox: no float math outside the model.

    uv run python export_uint8.py   # writes model/router_uint8.onnx
"""
import json
from pathlib import Path

import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper

here = Path(__file__).parent / "model"
spec = json.loads((here / "labels.json").read_text())
pp = spec["preprocessing"]
base = onnx.load(here / spec["model"])
in_name = spec["input"]["name"]
pfx = "pre_"

# rename the base model's input so our preprocessing feeds it
inner = onnx.compose.add_prefix(base, prefix="m_")
inner_in = "m_" + in_name

mean = np.array(pp["mean"], dtype=np.float32).reshape(1, 1, 1, 3) * 255.0
std = np.array(pp["std"], dtype=np.float32).reshape(1, 1, 1, 3) * 255.0

pre = helper.make_graph(
    nodes=[
        helper.make_node("Cast", ["image_u8"], [pfx + "f"], to=TensorProto.FLOAT),
        helper.make_node("Sub", [pfx + "f", pfx + "mean"], [pfx + "c"]),
        helper.make_node("Div", [pfx + "c", pfx + "std"], [pfx + "n"]),
        helper.make_node("Transpose", [pfx + "n"], [inner_in], perm=[0, 3, 1, 2]),
    ],
    name="preprocess",
    inputs=[helper.make_tensor_value_info("image_u8", TensorProto.UINT8, ["N", 512, 512, 3])],
    outputs=[helper.make_tensor_value_info(inner_in, TensorProto.FLOAT, ["N", 3, 512, 512])],
    initializer=[numpy_helper.from_array(mean, pfx + "mean"), numpy_helper.from_array(std, pfx + "std")],
)
pre_model = helper.make_model(pre, opset_imports=inner.opset_import, ir_version=inner.ir_version)

merged = onnx.compose.merge_models(pre_model, inner, io_map=[(inner_in, inner_in)])
# expose outputs under their original names, in labels.json order
for o in merged.graph.output:
    o.name = o.name.removeprefix("m_")
for n in merged.graph.node:
    n.output[:] = [x.removeprefix("m_") if x.removeprefix("m_") in {s["name"] for s in spec["outputs"]} else x for x in n.output]
order = [s["name"] for s in spec["outputs"]]
outs = {o.name: o for o in merged.graph.output}
del merged.graph.output[:]
merged.graph.output.extend([outs[n] for n in order])
onnx.checker.check_model(merged)
onnx.save(merged, here / "router_uint8.onnx")

# parity check against the float model on random letterboxed input
import onnxruntime as ort

x8 = np.random.default_rng(0).integers(0, 256, (1, 512, 512, 3), dtype=np.uint8)
xf = ((x8.astype(np.float32) / 255.0 - np.array(pp["mean"], np.float32)) / np.array(pp["std"], np.float32)).transpose(0, 3, 1, 2)
a = ort.InferenceSession(str(here / spec["model"])).run(order, {in_name: xf})
b = ort.InferenceSession(str(here / "router_uint8.onnx")).run(order, {"image_u8": x8})
print("max abs diff:", max(float(np.abs(p - q).max()) for p, q in zip(a, b)))
