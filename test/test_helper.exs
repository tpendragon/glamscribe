# Tests tagged :parity (slow: Elixir vs Python model decisions over the eval
# pages) are skipped unless asked for: `mix test --include parity`.
# Tests tagged :layout_onnx need model_server/models/pp_doclayout_v3.onnx
# (model_server/scripts/export_layout_onnx.py) and are skipped without it.
# Tests tagged :eval_images read eval page images, which aren't in git:
# `mix ocr.evals.fetch_images --ids #{Enum.join(GlamScribe.TestEvalImages.ids(), ",")}`
# (CI does), else they're skipped.
exclude =
  [:parity] ++
    if(GlamScribe.LayoutModel.available?(), do: [], else: [:layout_onnx]) ++
    if GlamScribe.TestEvalImages.present?(), do: [], else: [:eval_images]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(GlamScribe.Repo, :manual)
