# Tests tagged :known_bug document suspected bugs in lib/; run them with
# `mix test --include known_bug`.
ExUnit.start(exclude: [:known_bug])
Ecto.Adapters.SQL.Sandbox.mode(OcrRunner.Repo, :manual)
