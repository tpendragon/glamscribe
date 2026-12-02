defmodule GlamScribe.Workers.RunEvalTest do
  # global Req stub and app env (models, pipelines, eval set)
  use GlamScribe.DataCase, async: false
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import GlamScribe.TaskHelpers
  alias GlamScribe.Evals.Run
  alias GlamScribe.Workers.RunEval

  @moduletag :capture_log

  setup do
    t_page_pipeline()
    :ok
  end

  describe "RunEval" do
    setup do
      eval_set([
        %{id: "en_a", category: "en_print", gt: "Hello page."},
        %{id: "ru_a", category: "ru_print", gt: "Привет"}
      ])

      stub_ocr("Hello page.")
      :ok
    end

    test "runs the pipeline over the eval set and records a finished run" do
      assert :ok =
               perform_job(RunEval, %{pipeline: "t-page", notes: "from a job", layout: false})

      [run] = Repo.all(Run) |> Repo.preload(:results)
      assert %{pipeline: "t-page", status: "done", notes: "from a job"} = run
      assert run.config["layout"] == false
      assert length(run.results) == 2
    end

    test "categories narrow the pages" do
      assert :ok = perform_job(RunEval, %{pipeline: "t-page", categories: ["en"]})
      [run] = Repo.all(Run) |> Repo.preload(:results)
      assert Enum.map(run.results, & &1.page_key) == ["en_a"]
      assert run.config["layout"] == true
    end

    test "timeout and backoff" do
      assert RunEval.timeout(%Oban.Job{}) == :timer.hours(6)
      assert RunEval.backoff(%Oban.Job{attempt: 2}) == 60
    end
  end
end
