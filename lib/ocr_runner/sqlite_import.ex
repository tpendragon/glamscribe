defmodule OcrRunner.SqliteImport do
  @moduledoc """
  Copies eval runs, eval results and routing approvals from a SQLite-era
  dev database into Postgres (`mix ocr.import_sqlite PATH`), keeping their
  ids and resetting the id sequences. Library items/pages and volunteer
  accounts are not copied: they start fresh.

  The SQLite file is read with the `sqlite3` command-line tool in read-only
  mode (`-readonly -json`), so the app needs no SQLite driver. The target
  tables must be empty: the copy runs in one transaction, so a failed import
  leaves nothing behind and can simply be run again.
  """

  alias OcrRunner.Evals.{Result, Run}
  alias OcrRunner.Repo
  alias OcrRunner.Routing.Approval

  @batch 500

  # {schema, table, columns, how each column converts}
  @tables [
    {Run, "eval_runs",
     [
       id: :integer,
       pipeline: :string,
       notes: :string,
       config: :map,
       summary: :map,
       status: :string,
       inserted_at: :naive,
       updated_at: :naive
     ]},
    {Result, "eval_results",
     [
       id: :integer,
       eval_run_id: :integer,
       page_key: :string,
       category: :string,
       cer: :float,
       wer: :float,
       bow_f1: :float,
       elapsed_ms: :integer,
       output: :string,
       regions: :map_list,
       stats: :map,
       inserted_at: :naive,
       updated_at: :naive
     ]},
    {Approval, "routing_approvals",
     [
       id: :integer,
       cell_id: :string,
       accurate: :string,
       volunteer: :string,
       read: :map,
       evidence: :map,
       approved_by: :string,
       inserted_at: :naive
     ]}
  ]

  @doc """
  Imports from the SQLite file at `path`. Returns `{:ok, %{table => rows}}`
  or `{:error, reason}`. Option `:sqlite3`: the CLI to run (default: the
  `sqlite3` on PATH).
  """
  def run(path, opts \\ []) do
    with {:ok, bin} <- sqlite3(opts),
         :ok <- readable(path),
         :ok <- empty_targets() do
      Repo.transaction(
        fn ->
          for {schema, table, cols} <- @tables, into: %{} do
            case copy(bin, path, schema, table, cols) do
              {:ok, n} -> {table, n}
              {:error, reason} -> Repo.rollback(reason)
            end
          end
        end,
        timeout: :infinity
      )
    end
  end

  defp sqlite3(opts) do
    name = Keyword.get(opts, :sqlite3, "sqlite3")

    case System.find_executable(name) do
      nil -> {:error, "the sqlite3 command-line tool (#{name}) was not found"}
      bin -> {:ok, bin}
    end
  end

  defp readable(path) do
    if File.regular?(path), do: :ok, else: {:error, "no SQLite database at #{path}"}
  end

  defp empty_targets do
    case Enum.filter(@tables, fn {schema, _, _} -> Repo.exists?(schema) end) do
      [] ->
        :ok

      full ->
        names = Enum.map_join(full, ", ", &elem(&1, 1))
        {:error, "target tables are not empty (#{names}); import into a fresh database"}
    end
  end

  # copy one table in id order, @batch rows at a time
  defp copy(bin, path, schema, table, cols, after_id \\ 0, total \\ 0) do
    names = Enum.map_join(cols, ", ", fn {c, _} -> ~s("#{c}") end)

    sql =
      "SELECT #{names} FROM \"#{table}\" WHERE id > #{after_id} ORDER BY id LIMIT #{@batch}"

    with {:ok, rows} <- query(bin, path, sql) do
      case rows do
        [] ->
          reset_sequence(table)
          {:ok, total}

        rows ->
          entries = Enum.map(rows, &convert(&1, cols))
          {n, _} = Repo.insert_all(schema, entries)
          copy(bin, path, schema, table, cols, List.last(entries).id, total + n)
      end
    end
  end

  defp query(bin, path, sql) do
    case System.cmd(bin, ["-readonly", "-json", path, sql], stderr_to_stdout: true) do
      {"", 0} -> {:ok, []}
      {out, 0} -> {:ok, Jason.decode!(out)}
      {out, _} -> {:error, "sqlite3 failed: #{String.trim(out)}"}
    end
  end

  defp convert(row, cols) do
    Map.new(cols, fn {col, kind} -> {col, cast(kind, row[Atom.to_string(col)])} end)
  end

  defp cast(_, nil), do: nil
  defp cast(:integer, v) when is_integer(v), do: v
  defp cast(:integer, v) when is_float(v), do: round(v)
  defp cast(:string, v), do: to_string(v)
  defp cast(:float, v) when is_number(v), do: v * 1.0
  defp cast(:map, v) when is_binary(v), do: Jason.decode!(v)
  defp cast(:map, v), do: v

  # ecto_sqlite3 stored `{:array, :map}` as a JSON array of JSON-encoded
  # strings; accept plain objects too
  defp cast(:map_list, v) when is_binary(v), do: cast(:map_list, Jason.decode!(v))

  defp cast(:map_list, list) when is_list(list),
    do: Enum.map(list, &if(is_binary(&1), do: Jason.decode!(&1), else: &1))

  defp cast(:naive, v) when is_binary(v) do
    v
    |> String.replace(" ", "T")
    |> String.trim_trailing("Z")
    |> NaiveDateTime.from_iso8601!()
    |> NaiveDateTime.truncate(:second)
  end

  defp reset_sequence(table) do
    Repo.query!(
      "SELECT setval(pg_get_serial_sequence($1, 'id'), COALESCE(MAX(id), 1), MAX(id) IS NOT NULL) FROM #{table}",
      [table]
    )
  end
end
