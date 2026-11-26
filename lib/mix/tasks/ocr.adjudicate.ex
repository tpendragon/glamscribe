defmodule Mix.Tasks.Ocr.Adjudicate do
  @shortdoc "Model-as-judge: mix ocr.adjudicate --run RUN_ID [--judge gemini-4-neon] [--only en,es]"
  @moduledoc """
  For each page in eval run `--run`, extracts disputed spans between the
  current ground truth and that run's output and asks the judge model to rule
  on each against the page image. Writes evals/adjudication_<judge>/<page>.json
  and prints a summary. Does not modify ground truth.
  """
  use Mix.Task
  import Ecto.Query

  @switches [run: :integer, judge: :string, only: :string, max_spans: :integer]

  def parse_args(args) do
    case OptionParser.parse(args, strict: @switches) do
      {_, _, [_ | _] = bad} -> Mix.raise("unknown or invalid option(s): #{inspect(bad)}")
      {opts, [], []} -> if opts[:run], do: opts, else: Mix.raise("--run RUN_ID is required")
      {_, extra, []} -> Mix.raise("unexpected arguments: #{inspect(extra)}")
    end
  end

  @impl true
  def run(args) do
    opts = parse_args(args)
    Mix.Task.run("app.config")
    Logger.configure(level: :info)
    {:ok, _} = Application.ensure_all_started([:ecto_sql, :ecto_sqlite3, :req])
    {:ok, _} = OcrRunner.Repo.start_link()

    judge = opts[:judge] || "gemini-4-neon"
    prefixes = if opts[:only], do: String.split(opts[:only], ","), else: nil
    max_spans = opts[:max_spans] || 120
    out_dir = Path.join(OcrRunner.Evals.eval_dir(), "adjudication_#{judge}")
    File.mkdir_p!(out_dir)
    pages = Map.new(OcrRunner.Evals.pages(), &{&1.id, &1})

    results =
      OcrRunner.Repo.all(
        from r in OcrRunner.Evals.Result,
          where: r.eval_run_id == ^opts[:run],
          order_by: r.page_key
      )
      |> Enum.filter(fn r ->
        prefixes == nil or Enum.any?(prefixes, &String.starts_with?(r.page_key, &1))
      end)

    tally =
      Enum.reduce(results, %{}, fn r, acc ->
        p = pages[r.page_key]

        spans =
          OcrRunner.Adjudicate.spans(p.ground_truth || "", r.output || "") |> Enum.take(max_spans)

        if spans == [] do
          acc
        else
          case OcrRunner.Adjudicate.judge(p, spans, model: judge) do
            {:ok, rulings, usd} ->
              by_id = Map.new(rulings, &{&1["id"], &1})
              merged = Enum.map(spans, &Map.merge(&1, by_id[&1.id] || %{"ruling" => "MISSING"}))

              File.write!(
                Path.join(out_dir, r.page_key <> ".json"),
                Jason.encode!(
                  %{page: r.page_key, run: opts[:run], judge: judge, usd: usd, disputes: merged},
                  pretty: true
                )
              )

              counts = Enum.frequencies_by(merged, &{&1.kind, &1["ruling"]})

              Mix.shell().info(
                "#{r.page_key}: #{length(spans)} disputes #{inspect(counts)} $#{Float.round(usd, 4)}"
              )

              Map.merge(acc, counts, fn _, a, b -> a + b end)

            {:error, e} ->
              Mix.shell().error("#{r.page_key}: #{inspect(e) |> String.slice(0, 200)}")
              acc
          end
        end
      end)

    Mix.shell().info("\nTOTAL by {kind, ruling}: #{inspect(tally)}")
    Mix.shell().info("Gemini spend so far: $#{Float.round(OcrRunner.Gemini.spent(), 3)}")
  end
end
