# Tests tagged :known_bug document suspected bugs in lib/; run them with
# `mix test --include known_bug`.
# Tests tagged :layout_onnx need model_server/models/pp_doclayout_v3.onnx
# (model_server/scripts/export_layout_onnx.py) and are skipped without it.
exclude =
  [:known_bug] ++
    if OcrRunner.LayoutModel.available?(), do: [], else: [:layout_onnx]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(OcrRunner.Repo, :manual)
