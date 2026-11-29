# Tests tagged :parity (slow: Elixir vs Python model decisions over the eval
# pages) are skipped unless asked for: `mix test --include parity`.
# Tests tagged :layout_onnx need model_server/models/pp_doclayout_v3.onnx
# (model_server/scripts/export_layout_onnx.py) and are skipped without it.
exclude =
  [:parity] ++
    if OcrRunner.LayoutModel.available?(), do: [], else: [:layout_onnx]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(OcrRunner.Repo, :manual)
