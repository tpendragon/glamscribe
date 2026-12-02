defmodule Mix.Tasks.Ocr.Rescore do
  @shortdoc "Recompute metrics for all stored eval results against current ground truth"
  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Ocr.Boot.start()
    n = GlamScribe.Evals.rescore_all()
    Mix.shell().info("rescored #{n} runs")
  end
end
