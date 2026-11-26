defmodule Mix.Tasks.Ocr.Eval do
  @shortdoc "Run a pipeline over the eval set: mix ocr.eval PIPELINE [--only en,ru] [--no-layout] [--notes ...]"
  use Mix.Task

  @impl true
  def run(args) do
    {opts, [pipeline], _} =
      OptionParser.parse(args,
        strict: [only: :string, layout: :boolean, notes: :string, concurrency: :integer]
      )

    Logger.configure(level: :info)
    Mix.Task.run("app.start")

    eval_opts =
      [notes: opts[:notes], layout: Keyword.get(opts, :layout, true)]
      |> then(fn o ->
        if opts[:only], do: [{:categories, String.split(opts[:only], ",")} | o], else: o
      end)
      |> then(fn o ->
        if opts[:concurrency], do: [{:concurrency, opts[:concurrency]} | o], else: o
      end)

    {:ok, run, results} = OcrRunner.Evals.run(pipeline, eval_opts)

    Mix.shell().info("\nrun #{run.id} pipeline=#{pipeline}")

    for r <- results do
      Mix.shell().info(
        :io_lib.format(
          "~-34s cer=~6.3f wer=~6.3f bow_f1=~6.3f ~6.1fs ~s",
          [
            r.page_key,
            r.cer,
            r.wer,
            r.bow_f1,
            r.elapsed_ms / 1000,
            inspect(r.stats["tiers_used"] || r.stats[:tiers_used])
          ]
        )
        |> to_string()
      )
    end

    Mix.shell().info("summary: " <> Jason.encode!(run.summary["overall"]))
    for {c, s} <- run.summary["by_category"], do: Mix.shell().info("  #{c}: #{Jason.encode!(s)}")
  end
end
