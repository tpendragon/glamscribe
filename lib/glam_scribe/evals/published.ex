defmodule GlamScribe.Evals.Published do
  @moduledoc """
  The published eval results: what production shows on `/evals` and weighs
  in `/evals/routing`, without every run ever made.

  `mix ocr.evals.publish` folds the run records (`evals/runs/*.json`,
  `GlamScribe.Evals.Records`) into `evals/published/`: one record per model
  and read setting (per routing candidate, `GlamScribe.RoutingPolicy.candidate/2`,
  so a model's native builds merge), holding its newest valid result on every
  page. Some runs cover only a few categories, so taking the newest run
  alone would lose pages; this keeps exactly the evidence the routing reads.
  Runs marked INVALID in their notes are left out.

  Each deploy loads the folder (`GlamScribe.Release.load_evals/0`): a file
  not yet loaded, or changed since, replaces the run it last loaded as, and
  runs from files no longer published are removed. Other runs (evals run in
  production) are left alone.
  """

  import Ecto.Query
  alias GlamScribe.Evals.{Records, Result, Run}
  alias GlamScribe.{Repo, RoutingPolicy}

  @doc "Where the published records are (app env `:eval_published_dir` overrides)."
  def dir,
    do:
      Application.get_env(
        :glam_scribe,
        :eval_published_dir,
        Path.join(GlamScribe.Evals.eval_dir(), "published")
      )

  @doc """
  Fold run records (`[{file, record}]`, as in `evals/runs/`) into published
  records, `%{file name => record}`, without outputs on the pages in
  `gold_ids`.
  """
  def build(records, gold_ids \\ GlamScribe.Evals.gold_ids()) do
    records
    |> Enum.reject(fn {_, r} -> String.contains?(r["notes"] || "", "INVALID") end)
    |> Enum.sort_by(fn {_, r} -> {r["at"], r["id"]} end)
    |> Enum.group_by(fn {_, r} -> key(r) end)
    |> Map.new(fn {_, group} -> fold(group, gold_ids) end)
  end

  defp key(r) do
    RoutingPolicy.candidate(r["pipeline"], r["config"]) ||
      {:unrouted, r["pipeline"], (r["config"] || %{})["layout"] != false}
  end

  # the group in run order: later runs win per page. Each page keeps its
  # output, so /evals/pages/:key shows it, except on gold pages (admin-only)
  defp fold(group, gold_ids) do
    {_, latest} = List.last(group)

    pages =
      group
      |> Enum.flat_map(fn {_, r} -> r["pages"] || [] end)
      |> Enum.reduce(%{}, &Map.put(&2, &1["page"], &1))
      |> Map.values()
      |> Enum.map(
        &if(MapSet.member?(gold_ids, &1["page"]), do: Map.delete(&1, "output"), else: &1)
      )
      |> Enum.sort_by(& &1["page"])

    config =
      (latest["config"] || %{})
      |> Map.drop(["categories", "loaded_from", "sources"])
      |> Map.put("runs", Enum.map(group, fn {file, _} -> file end))

    record = %{
      "pipeline" => latest["pipeline"],
      "notes" => latest["notes"],
      "at" => latest["at"],
      "config" => config,
      "summary" => GlamScribe.Evals.summarize(Enum.map(pages, &result/1)),
      "pages" => pages
    }

    {file_name(latest), record}
  end

  defp result(p) do
    %Result{
      category: p["category"],
      cer: p["cer"],
      wer: p["wer"],
      bow_f1: p["bow_f1"],
      elapsed_ms: p["elapsed_ms"] || 0,
      stats: p["stats"] || %{}
    }
  end

  defp file_name(r) do
    read =
      case (r["config"] || %{})["read"] do
        read when is_map(read) and read != %{} ->
          "__" <> (read |> Enum.sort() |> Enum.map_join("_", fn {k, v} -> "#{k}-#{v}" end))

        _ ->
          ""
      end

    layout = if (r["config"] || %{})["layout"] == false, do: "__nolayout", else: ""
    String.replace(r["pipeline"] <> read <> layout, ~r/[^A-Za-z0-9._-]+/, "+") <> ".json"
  end

  @doc """
  Write the published records for the run records in `runs_dir` to `dir`,
  replacing what's there. Returns how many.
  """
  def publish(runs_dir \\ Records.dir(), dir \\ dir()) do
    published =
      Path.join(runs_dir, "*.json")
      |> Path.wildcard()
      |> Enum.map(&{Path.basename(&1), &1 |> File.read!() |> Jason.decode!()})
      |> build()

    File.mkdir_p!(dir)
    for f <- Path.wildcard(Path.join(dir, "*.json")), do: File.rm!(f)

    for {name, r} <- published,
        do: File.write!(Path.join(dir, name), [Jason.encode_to_iodata!(r, pretty: true), "\n"])

    map_size(published)
  end

  @doc """
  Bring the database's published runs in line with `dir`. Returns
  `%{loaded: n, unchanged: n, removed: n}`.
  """
  def load(dir \\ dir()) do
    files = Path.join(dir, "*.json") |> Path.wildcard() |> Enum.sort()
    names = Enum.map(files, &Path.basename/1)

    {removed, _} =
      Repo.delete_all(
        from r in Run,
          where:
            fragment("?->>'published_from' IS NOT NULL", r.config) and
              fragment("?->>'published_from'", r.config) not in ^names
      )

    Enum.reduce(files, %{loaded: 0, unchanged: 0, removed: removed}, fn path, acc ->
      bytes = File.read!(path)
      name = Path.basename(path)
      sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      current = from r in Run, where: fragment("?->>'published_from' = ?", r.config, ^name)

      if Repo.exists?(where(current, [r], fragment("?->>'sha256' = ?", r.config, ^sha))) do
        %{acc | unchanged: acc.unchanged + 1}
      else
        r = Jason.decode!(bytes)

        Repo.transaction(fn ->
          Repo.delete_all(current)

          Records.insert(
            r,
            Map.merge(r["config"] || %{}, %{"published_from" => name, "sha256" => sha})
          )
        end)

        %{acc | loaded: acc.loaded + 1}
      end
    end)
  end
end
