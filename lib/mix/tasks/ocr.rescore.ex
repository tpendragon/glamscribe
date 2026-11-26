defmodule Mix.Tasks.Ocr.Rescore do
  @shortdoc "Recompute metrics for all stored eval results against current ground truth"
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.run("app.config")
    Logger.configure(level: :info)
    {:ok, _} = Application.ensure_all_started([:ecto_sql, :ecto_sqlite3])
    {:ok, _} = OcrRunner.Repo.start_link()
    n = OcrRunner.Evals.rescore_all()
    Mix.shell().info("rescored #{n} runs")
  end
end
