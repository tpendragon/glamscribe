defmodule Mix.Tasks.Ocr.ImportSqlite do
  @shortdoc "Copy eval runs/results and routing approvals from a SQLite dev db into Postgres"
  @moduledoc """
  Copies eval runs, eval results and routing approvals from a SQLite-era
  dev database into the configured Postgres database, keeping ids.
  Library items/pages and volunteer accounts are not copied.

      mix ocr.import_sqlite ../ocr_runner/ocr_runner_dev.db

  The SQLite file is opened read-only with the `sqlite3` CLI (`--sqlite3
  PATH` to use another binary). The target tables must be empty.
  """
  use Mix.Task

  @impl true
  def run(args) do
    case OptionParser.parse(args, strict: [sqlite3: :string]) do
      {opts, [path], []} ->
        Mix.Task.run("app.start")

        case OcrRunner.SqliteImport.run(Path.expand(path), Keyword.take(opts, [:sqlite3])) do
          {:ok, counts} ->
            for {table, n} <- Enum.sort(counts), do: Mix.shell().info("#{table}: #{n} rows")

          {:error, reason} ->
            Mix.raise("import failed: #{reason}")
        end

      _ ->
        Mix.raise("usage: mix ocr.import_sqlite PATH [--sqlite3 BIN]")
    end
  end
end
