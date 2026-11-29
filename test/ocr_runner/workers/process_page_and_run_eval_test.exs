defmodule OcrRunner.Workers.ProcessPageAndRunEvalTest do
  # global Req stub and app env (models, pipelines, eval set)
  use OcrRunner.DataCase, async: false
  use OcrRunner.HTTPStub
  use Oban.Testing, repo: OcrRunner.Repo

  import OcrRunner.TaskHelpers
  alias OcrRunner.Evals.Run
  alias OcrRunner.Library.Page
  alias OcrRunner.Workers.{ProcessPage, RunEval}

  @moduletag :capture_log

  setup do
    t_page_pipeline()
    item = OcrRunner.LibraryFixtures.item!(pages: 1)
    %{page: Repo.get_by!(Page, item_id: item.id)}
  end

  describe "ProcessPage" do
    test "OCRs the page with the job's pipeline", %{page: page} do
      stub_ocr("Hello page.")
      assert :ok = perform_job(ProcessPage, %{page_id: page.id, pipeline: "t-page"})
      assert %{status: "done", text: "Hello page."} = Repo.get!(Page, page.id)
    end

    test "a failed page is an error for Oban to retry", %{page: page} do
      stub_ocr(:error)

      assert {:error, msg} = perform_job(ProcessPage, %{page_id: page.id, pipeline: "t-page"})
      assert msg =~ "model_failed"
      assert Repo.get!(Page, page.id).status == "error"
    end

    test "gives a page up to 30 minutes" do
      assert ProcessPage.timeout(%Oban.Job{}) == :timer.minutes(30)
    end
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
