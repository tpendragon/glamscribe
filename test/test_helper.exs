# Tests tagged :known_bug document suspected bugs in lib/; run them with
# `mix test --include known_bug`.
# Tests tagged :layout_onnx need model_server/models/pp_doclayout_v3.onnx
# (model_server/scripts/export_layout_onnx.py) and are skipped without it.
# Tests tagged :sqlite3 (the SQLite importer) need the sqlite3 CLI.
exclude =
  [:known_bug] ++
    if(OcrRunner.LayoutModel.available?(), do: [], else: [:layout_onnx]) ++
    if System.find_executable("sqlite3"), do: [], else: [:sqlite3]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(OcrRunner.Repo, :manual)
