defmodule GlamScribe.EvalRecordsTest do
  use GlamScribe.DataCase, async: false

  import GlamScribe.TaskHelpers, only: [capture_shell: 0, shell_text: 0]
  alias Mix.Tasks.Ocr.Evals.LoadRuns
  alias GlamScribe.Evals.{Records, Result, Run}
  alias GlamScribe.RoutingPolicy

  @moduletag :capture_log

  setup do
    dir = Path.join(System.tmp_dir!(), "eval_runs_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp record(dir, id, at, pipeline, cer, extra \\ %{}) do
    r =
      Map.merge(
        %{
          id: id,
          pipeline: pipeline,
          notes: "a note",
          config: %{"layout" => true},
          summary: %{"overall" => %{"cer_w" => cer}},
          at: at,
          pages: [
            %{
              page: "en_print__x_001",
              category: "en_print",
              cer: cer,
              wer: 0.1,
              bow_f1: 0.9,
              elapsed_ms: 12.6,
              stats: %{"ref_chars" => 100},
              output: "read #{cer}"
            }
          ]
        },
        extra
      )

    File.write!(Path.join(dir, "#{id}_#{pipeline}.json"), Jason.encode!(r))
  end

  test "loads the records in run order, as finished runs the routing evidence reads", %{dir: dir} do
    # the later run (by time) wins for the page, whatever the file names say
    record(dir, 9, "2026-11-02T10:00:00", "tesseract", 0.2)
    record(dir, 3, "2026-11-01T10:00:00", "tesseract", 0.5)

    assert Records.load(dir) == %{loaded: 2, skipped: 0}

    [first, second] = Repo.all(from r in Run, order_by: r.id)
    assert first.config["loaded_from"] == "3_tesseract.json" and second.status == "done"
    assert second.inserted_at == ~N[2026-11-02 10:00:00]

    assert %Result{elapsed_ms: 13, cer: 0.2, output: "read 0.2"} =
             Repo.get_by!(Result, eval_run_id: second.id)

    assert RoutingPolicy.evidence()[{"tesseract", nil}] == %{"en_print__x_001" => {0.2, 100}}

    # loaded already: skipped
    assert Records.load(dir) == %{loaded: 0, skipped: 2}
  end

  test "a record the database itself wrote (same id and pipeline) isn't loaded twice", %{dir: dir} do
    run = Repo.insert!(%Run{pipeline: "ovis", status: "done"})
    record(dir, run.id, "2026-11-01T10:00:00", "ovis", 0.1)
    record(dir, run.id, "2026-11-01T11:00:00", "tesseract", 0.1, %{pages: nil, config: nil})

    assert Records.load(dir) == %{loaded: 1, skipped: 1}

    assert Repo.get_by!(Run, pipeline: "tesseract").config == %{
             "loaded_from" => "#{run.id}_tesseract.json"
           }
  end

  test "mix ocr.evals.load_runs loads a folder and says how many", %{dir: dir} do
    capture_shell()
    record(dir, 1, "2026-11-01T10:00:00", "tesseract", 0.2)
    LoadRuns.run([dir])
    assert shell_text() =~ "eval runs: 1 loaded, 0 already in the database"

    # restored after: test config keeps eval run files out of evals/runs
    GlamScribe.TestEnv.put_env(:eval_runs_dir, dir)
    assert Records.dir() == dir
    LoadRuns.run([])
    assert shell_text() =~ "0 loaded, 1 already"
  end
end
