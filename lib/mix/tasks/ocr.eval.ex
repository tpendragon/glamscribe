defmodule Mix.Tasks.Ocr.Eval do
  @shortdoc "Run a pipeline over the eval set: mix ocr.eval PIPELINE [--only en,ru] [--no-layout] [--notes ...]"
  use Mix.Task

  @impl true
  def run(args) do
    {opts, [pipeline], _} =
      OptionParser.parse(args,
        strict: [
          only: :string,
          layout: :boolean,
          notes: :string,
          concurrency: :integer,
          enqueue: :boolean,
          priority: :integer
        ]
      )

    Logger.configure(level: :info)

    if opts[:enqueue] do
      Mix.Task.run("app.config")
      {:ok, _} = Application.ensure_all_started([:ecto_sql, :ecto_sqlite3, :oban])
      {:ok, _} = OcrRunner.Repo.start_link()

      {:ok, _} =
        Oban.start_link(
          Keyword.merge(Application.fetch_env!(:ocr_runner, Oban), queues: false, plugins: false)
        )

      {:ok, job} =
        OcrRunner.Evals.enqueue(pipeline,
          notes: opts[:notes],
          layout: Keyword.get(opts, :layout, true),
          categories: opts[:only] && String.split(opts[:only], ","),
          priority: opts[:priority] || 0
        )

      Mix.shell().info("queued eval job #{job.id} (#{pipeline}); watch at /evals/queue")
      exit(:normal)
    end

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
