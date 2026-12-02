# model_server — layout model files and export scripts

PP-DocLayoutV3 (PaddlePaddle, Apache-2.0) runs in-process in the Elixir app
(`GlamScribe.LayoutModel`, ONNX via Ortex) and in volunteers' browsers. This
directory holds what that needs:

- `models/` — `pp_doclayout_v3.onnx` (and the fp16 copy browsers use), served
  to volunteers by the endpoint. Fetch them with `mix ocr.fetch_models page-models`
  or regenerate them with `scripts/export_layout_onnx.py` /
  `scripts/quantize_layout_onnx.py`.
- `layout.py` — the Python reference implementation (HF transformers port,
  `PaddlePaddle/PP-DocLayoutV3_safetensors`) whose post-processing
  `GlamScribe.LayoutModel` follows; `router/script_prep.py layout` uses it.
- `scripts/` — ONNX export scripts.

The Python environment is pinned to `model_server/.venv` (devbox otherwise
exports a repo-wide `UV_PROJECT_ENVIRONMENT`):

```sh
devbox run -- model_server/uv.sh sync      # first time
devbox run -- model_server/uv.sh run --frozen python scripts/export_layout_onnx.py
```
