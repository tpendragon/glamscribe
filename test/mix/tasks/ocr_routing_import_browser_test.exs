defmodule Mix.Tasks.Ocr.RoutingImportBrowserTest do
  # approvals write a temporary approved table through app env
  use GlamScribe.DataCase, async: false

  import GlamScribe.TaskHelpers
  alias Mix.Tasks.Ocr.Evals.ImportBrowser
  alias Mix.Tasks.Ocr.Routing
  alias GlamScribe.{Evals, RoutingPolicy}
  alias GlamScribe.Evals.Run

  @moduletag :capture_log

  setup do
    capture_shell()
    path = Path.join(System.tmp_dir!(), "approved_#{System.unique_integer([:positive])}.json")
    put_env(:routing_approved, path)
    on_exit(fn -> File.rm(path) end)
    :ok
  end

  describe "ocr.routing" do
    setup do
      # English print: Chandra 0.02, browser Chandra 2 0.05 (outside the bar, but
      # the only browser read: volunteers read in browsers only)
      pages =
        Evals.pages()
        |> Enum.filter(&(&1.ground_truth && &1.category in ~w(en_print en_pamphlet)))
        |> Enum.map(&{&1.id, &1.category})

      for {pipeline, config, cer} <- [
            {"chandra-page-gguf-q8", %{"layout" => true}, 0.02},
            {"browser-chandra2",
             %{
               "browser" => true,
               "read" => %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}
             }, 0.05}
          ] do
        eval_run!(
          %{pipeline: pipeline, config: config},
          Enum.map(pages, fn {id, cat} -> {id, cat, cer, ""} end)
        )
      end

      :ok
    end

    test "lists the proposals that differ from the approved table" do
      Routing.run([])
      out = shell_text()
      assert out =~ "english-print"
      assert out =~ "->  accurate chandra-page, volunteers browser-chandra2"
    end

    test "approves named cells, then has nothing left to approve" do
      Routing.run(~w(approve english-print --by tester))
      assert [{:info, "approved: english-print"}] = shell_output()
      assert [%{approved_by: "tester"}] = RoutingPolicy.history("english-print")

      Routing.run(~w(approve english-print))
      assert [{:info, "nothing to approve"}] = shell_output()
    end

    test "approve --all, and approve with no cells is an error" do
      assert_raise Mix.Error, ~r/name the cells/, fn -> Routing.run(~w(approve)) end
      Routing.run(~w(approve --all))
      assert [{:info, "approved: " <> ids}] = shell_output()
      assert ids =~ "english-print"
    end

    test "export writes the choices in force" do
      out = Path.join(System.tmp_dir!(), "export_#{System.unique_integer([:positive])}.json")
      on_exit(fn -> File.rm(out) end)

      Routing.run(["export", out])
      assert [{:info, "wrote " <> ^out}] = shell_output()
      assert %{"cells" => %{"english-print" => _}} = out |> File.read!() |> Jason.decode!()
    end
  end

  describe "ocr.evals.import_browser" do
    setup do
      eval_set([%{id: "ar_manuscript__f28edcde_005", category: "ar_manuscript", gt: "كما قدر"}])

      file = Path.join(System.tmp_dir!(), "bench_#{System.unique_integer([:positive])}.json")

      File.write!(
        file,
        Jason.encode!(%{
          "results" => [
            %{"spec" => "ar_manuscript__f28edcde_005@1", "text" => "كما قدر", "elapsed_ms" => 5}
          ]
        })
      )

      on_exit(fn -> File.rm(file) end)
      %{bench: file}
    end

    test "imports a results file as a finished run with its read options", %{bench: file} do
      ImportBrowser.run(
        ~w(--pipeline browser-lighton3-1b --read page:1540:0:1200000 --max-new-tokens 900 --notes n) ++
          [file]
      )

      assert [{:info, "run #" <> line}] = shell_output()
      assert line =~ "1 pages, cer_w 0.0"
      [run] = Repo.all(Run)
      assert run.notes == "n"

      assert run.config["read"] == %{
               "mode" => "page",
               "max_side" => 1540,
               "max_pixels" => 1_200_000,
               "max_new_tokens" => 900
             }
    end

    test "--all imports every bench behind the browser routes" do
      ImportBrowser.run(["--all"])
      out = shell_output()
      assert length(out) == length(RoutingPolicy.browser_benches())
      assert length(Repo.all(Run)) == length(out)
    end

    test "missing pipeline, read or files is an error", %{bench: file} do
      assert_raise Mix.Error, ~r/need --pipeline/, fn ->
        ImportBrowser.run(["--pipeline", "browser-lighton3-1b", file])
      end
    end

    test "parse_read/1 and with_tokens/2" do
      assert ImportBrowser.parse_read(nil) == nil
      assert ImportBrowser.parse_read("page:1024") == %{"mode" => "page", "max_side" => 1024}

      assert ImportBrowser.parse_read("regions:1540:1024") ==
               %{"mode" => "regions", "max_side" => 1540, "page_max_side" => 1024}

      assert ImportBrowser.parse_read("page:1540::") == %{"mode" => "page", "max_side" => 1540}
      assert ImportBrowser.with_tokens(nil, 5) == nil
      assert ImportBrowser.with_tokens(%{"a" => 1}, nil) == %{"a" => 1}
    end
  end
end
