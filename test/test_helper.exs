# Tests tagged :known_bug document suspected bugs in lib/; run them with
# `mix test --include known_bug`.
# Tests tagged :layout_onnx need model_server/models/pp_doclayout_v3.onnx
# (model_server/scripts/export_layout_onnx.py) and are skipped without it.
exclude =
  if OcrRunner.LayoutModel.available?(), do: [:known_bug], else: [:known_bug, :layout_onnx]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(OcrRunner.Repo, :manual)
