defmodule Mix.Tasks.Ocr.Evals.Publish do
  @shortdoc "Fold evals/runs/ into evals/published/, what production loads"
  @moduledoc """
  Write `evals/published/`: per model and read setting, its newest result on
  every eval page, from the run records in `evals/runs/`
  (`GlamScribe.Evals.Published`). Commit the folder and deploy; the migrate
  step loads it.

      mix ocr.evals.publish
  """
  use Mix.Task

  @impl true
  def run(_args) do
    n = GlamScribe.Evals.Published.publish()
    Mix.shell().info("published #{n} eval records to #{GlamScribe.Evals.Published.dir()}")
  end
end
