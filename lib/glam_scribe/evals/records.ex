defmodule GlamScribe.Evals.Records do
  @moduledoc """
  The eval run records in `evals/runs/*.json` (one per finished run, written
  by `GlamScribe.Evals`) loaded back into the database, so a fresh checkout
  has the evidence behind the routing table (`mix ocr.routing`,
  `/evals/routing`) without re-running every model. Each record keeps its
  scores and stats per page, and its output (except on gold pages,
  `GlamScribe.Evals.public_output/3`), so `/evals/pages/:key` can show it.

  Records load in the order they were run, so where several runs measure a
  page the latest still wins. A record already in the database (the one that
  wrote it, or loaded before) is skipped.
  """

  import Ecto.Query
  alias GlamScribe.Evals.{Result, Run}
  alias GlamScribe.Repo

  @doc "Where the records are (app env `:eval_runs_dir` overrides)."
  def dir,
    do:
      Application.get_env(
        :glam_scribe,
        :eval_runs_dir,
        Path.join(GlamScribe.Evals.eval_dir(), "runs")
      )

  @doc "Load every record in `dir` not yet in the database. Returns `%{loaded: n, skipped: n}`."
  def load(dir \\ dir()) do
    records =
      Path.join(dir, "*.json")
      |> Path.wildcard()
      |> Enum.map(&{Path.basename(&1), &1 |> File.read!() |> Jason.decode!()})
      |> Enum.sort_by(fn {_, r} -> {r["at"], r["id"]} end)

    Enum.reduce(records, %{loaded: 0, skipped: 0}, fn {file, r}, acc ->
      if present?(file, r) do
        %{acc | skipped: acc.skipped + 1}
      else
        insert(r, Map.put(r["config"] || %{}, "loaded_from", file))
        %{acc | loaded: acc.loaded + 1}
      end
    end)
  end

  # the database that wrote it (same id and pipeline), or one it was loaded into
  defp present?(file, r) do
    Repo.exists?(
      from x in Run,
        where:
          (x.id == ^r["id"] and x.pipeline == ^r["pipeline"]) or
            fragment("?->>'loaded_from' = ?", x.config, ^file)
    )
  end

  @doc "Insert one record as a finished run with `config` (`GlamScribe.Evals.Published` too)."
  def insert(r, config) do
    at = r["at"] |> NaiveDateTime.from_iso8601!() |> NaiveDateTime.truncate(:second)

    Repo.transaction(fn ->
      run =
        Repo.insert!(%Run{
          pipeline: r["pipeline"],
          notes: r["notes"],
          config: config,
          summary: r["summary"] || %{},
          status: "done",
          inserted_at: at,
          updated_at: at
        })

      rows =
        for p <- r["pages"] || [] do
          %{
            eval_run_id: run.id,
            page_key: p["page"],
            category: p["category"],
            cer: p["cer"],
            wer: p["wer"],
            bow_f1: p["bow_f1"],
            elapsed_ms: p["elapsed_ms"] && round(p["elapsed_ms"]),
            stats: p["stats"] || %{},
            output: p["output"],
            regions: [],
            inserted_at: at,
            updated_at: at
          }
        end

      rows |> Enum.chunk_every(500) |> Enum.each(&Repo.insert_all(Result, &1))
    end)
  end
end
