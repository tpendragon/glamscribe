defmodule Mix.Tasks.Ocr.Evals.LoadRuns do
  @shortdoc "Load the eval run records in evals/runs/ into the database"
  @moduledoc """
  Load the recorded eval runs (`evals/runs/*.json`) into the database, so a
  fresh checkout can review the routing table (`mix ocr.routing`) without
  re-running every model. Records already in the database are skipped, so
  it's safe to run again after pulling new ones.

      mix ocr.evals.load_runs           # evals/runs/
      mix ocr.evals.load_runs DIR       # another folder of records
  """
  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.start")
    r = GlamScribe.Evals.Records.load(List.first(args) || GlamScribe.Evals.Records.dir())
    Mix.shell().info("eval runs: #{r.loaded} loaded, #{r.skipped} already in the database")
  end
end
