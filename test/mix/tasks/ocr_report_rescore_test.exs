defmodule Mix.Tasks.Ocr.ReportRescoreTest do
  use GlamScribe.DataCase, async: false

  import GlamScribe.TaskHelpers
  alias Mix.Tasks.Ocr.{Report, Rescore}
  alias GlamScribe.Evals.Result

  @moduletag :capture_log

  setup do
    capture_shell()
    :ok
  end

  describe "ocr.report" do
    setup do
      summary = fn cer ->
        %{
          "by_category" => %{"en_print" => %{"cer_w" => cer, "wer" => 0.5}},
          "overall" => %{"sec_per_page" => 2.5}
        }
      end

      old = eval_run!(%{pipeline: "glm", config: %{"layout" => true}, summary: summary.(0.4)})
      new = eval_run!(%{pipeline: "glm", config: %{"layout" => true}, summary: summary.(0.1)})

      page =
        eval_run!(%{
          pipeline: "glm",
          config: %{"layout" => false},
          summary: %{"by_category" => %{"ru_print" => %{"cer_w" => 0.2}}, "overall" => %{}}
        })

      _running = eval_run!(%{pipeline: "qwen", status: "running"})
      %{old: old, new: new, page: page}
    end

    test "latest finished run per pipeline and layout, by category", %{new: new, page: page} do
      Report.run([])
      [{:info, header} | rows] = shell_output()

      assert header =~ "pipeline (run)"
      assert header =~ "en"
      assert header =~ "ru"
      assert header =~ "s/page"

      assert [with_layout, whole_page] = Enum.map(rows, &elem(&1, 1))
      assert with_layout =~ "glm (#{new.id})"
      assert with_layout =~ "0.100"
      assert with_layout =~ "2.5"
      assert whole_page =~ "glm [page] (#{page.id})"
      # no en_print figure for the whole-page run
      assert whole_page =~ "-"
      assert whole_page =~ "0.200"
    end

    test "--runs restricts the runs and --metric picks the figure", %{old: old} do
      Report.run(["--runs", "#{old.id}", "--metric", "wer"])
      [{:info, _header}, {:info, row}] = shell_output()
      assert row =~ "glm (#{old.id})"
      assert row =~ "0.500"
    end
  end

  describe "ocr.rescore" do
    test "rescores finished runs against the current ground truth" do
      eval_set([%{id: "en_a", category: "en_print", gt: "Hello page."}])

      run =
        eval_run!(%{}, [
          {"en_a", "en_print", 0.9, "Hello page."},
          {"gone_page", "en_print", 0.7, "x"}
        ])

      Rescore.run([])
      assert [{:info, "rescored 1 runs"}] = shell_output()
      assert Repo.get_by!(Result, eval_run_id: run.id, page_key: "en_a").cer == 0.0
      assert Repo.get_by!(Result, eval_run_id: run.id, page_key: "gone_page").cer == 0.7
    end
  end
end
