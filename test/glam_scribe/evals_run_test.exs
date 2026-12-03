defmodule GlamScribe.EvalsRunTest do
  @moduledoc """
  `Evals.run/2`, `rescore_all/0`, `import_browser/4` and the UI queries over
  a small eval set in a temp dir, with the IIIF and model servers stubbed.
  """
  use GlamScribe.DataCase, async: false
  use GlamScribe.HTTPStub

  import ExUnit.CaptureLog
  alias GlamScribe.{Evals, HTTPStub}
  alias GlamScribe.Evals.{Result, Run}

  @svc "https://iiif.invalid/iiif/2/"

  setup do
    dir = Path.join(System.tmp_dir!(), "evals_run_#{System.unique_integer([:positive])}")
    gt = Path.join(dir, "ground_truth")
    File.mkdir_p!(gt)

    page = fn id, cat ->
      %{id: id, category: cat, image_service: @svc <> id, width: 1000, height: 2000}
    end

    File.write!(
      Path.join(dir, "pages.json"),
      Jason.encode!([
        page.("en_a", "en_print"),
        page.("en_b", "en_print"),
        page.("el_c", "el_print")
      ])
    )

    File.write!(Path.join(gt, "en_a.md"), "a b\n1 2")
    File.write!(Path.join(gt, "en_a.diplomatic.md"), "a b\n1 2")

    File.write!(
      Path.join(gt, "en_a.table.json"),
      Jason.encode!(%{"tables" => [%{"header" => ["a", "b"], "rows" => [["1", "2"]]}]})
    )

    File.write!(Path.join(gt, "en_b.md"), "unreadable")

    model = %{
      name: "t-ev",
      backend: :openai,
      url: "http://ocr.invalid",
      model: "t-ev",
      mode: :page,
      prompt: "OCR",
      logprobs: false
    }

    GlamScribe.TestEnv.put_env(:eval_dir, dir)
    GlamScribe.TestEnv.put_env(:models, %{"t-ev" => model})
    GlamScribe.TestEnv.put_env(:pipelines, %{"t-ev" => ["t-ev"]})
    on_exit(fn -> File.rm_rf(dir) end)

    HTTPStub.stub(fn conn ->
      cond do
        conn.request_path =~ "/en_b/" ->
          Plug.Conn.send_resp(conn, 404, "")

        String.ends_with?(conn.request_path, "/default.jpg") ->
          Plug.Conn.send_resp(conn, 200, "JPEG")

        conn.request_path == "/v1/chat/completions" ->
          Req.Test.json(conn, %{
            "choices" => [
              %{"message" => %{"content" => "a | b\n1 | 2"}, "finish_reason" => "stop"}
            ],
            "usage" => %{"completion_tokens" => 5}
          })
      end
    end)

    %{dir: dir}
  end

  test "run/2 scores each ground-truthed page, records errors, and summarizes" do
    {{:ok, run, results}, _log} =
      with_log(fn -> Evals.run("t-ev", layout: false, notes: "n") end)

    assert run.status == "done" and run.notes == "n"
    assert run.config.layout == false
    assert %{"overall" => %{"pages" => 2}} = run.summary
    assert [a, b] = Enum.sort_by(results, & &1.page_key)

    assert a.page_key == "en_a" and a.cer == 0.0
    assert a.stats.cer_diplomatic == 0.0
    assert a.stats.table.row_f1 == 1.0

    assert b.page_key == "en_b" and b.output == ""
    assert b.stats.error =~ "404"
  end

  test "the run record keeps each page's output, but not a gold page's", %{dir: dir} do
    runs = Path.join(dir, "runs")
    GlamScribe.TestEnv.put_env(:eval_runs_dir, runs)

    pages = dir |> Path.join("pages.json") |> File.read!() |> Jason.decode!()

    File.write!(
      Path.join(dir, "pages.json"),
      Jason.encode!(
        Enum.map(pages, &if(&1["id"] == "en_b", do: Map.put(&1, "gold", true), else: &1))
      )
    )

    {{:ok, run, _}, _log} = with_log(fn -> Evals.run("t-ev", layout: false) end)

    [file] = Path.wildcard(Path.join(runs, "*_#{run.id}_t-ev.json"))

    pages =
      file |> File.read!() |> Jason.decode!() |> Map.fetch!("pages") |> Map.new(&{&1["page"], &1})

    assert pages["en_a"]["output"] =~ "a | b"
    refute Map.has_key?(pages["en_b"], "output")
  end

  test "public_output/3: text off gold pages only" do
    gold = MapSet.new(["g"])
    assert Evals.public_output("p", "text", gold) == %{output: "text"}
    assert Evals.public_output("g", "text", gold) == %{}
    assert Evals.public_output("p", nil, gold) == %{}
  end

  test "run/2: categories filter pages; layout runs by default" do
    GlamScribe.FakeLayout.put(GlamScribe.FakeLayout.result([]))
    {{:ok, run, results}, _log} = with_log(fn -> Evals.run("t-ev", categories: ["en_"]) end)
    assert run.config.categories == ["en_"]
    assert [r] = Enum.filter(results, &(&1.page_key == "en_a"))
    assert r.cer == 0.0
  end

  test "rescore_all/0 re-scores saved outputs against the current ground truth", %{dir: dir} do
    {:ok, run, _} = Evals.run("t-ev", layout: false, categories: ["en_print"])

    gone = Repo.insert!(%Run{pipeline: "t-ev", status: "done"})

    Repo.insert!(%Result{
      eval_run_id: gone.id,
      page_key: "gone",
      category: "x",
      cer: 0.5,
      wer: 0.5,
      bow_f1: 0.5,
      elapsed_ms: 0,
      output: ""
    })

    File.write!(Path.join([dir, "ground_truth", "en_a.md"]), "something else entirely")
    assert Evals.rescore_all() == 2

    a = Repo.get_by!(Result, eval_run_id: run.id, page_key: "en_a")
    assert a.cer > 0.5
    assert a.stats["cer_diplomatic"] == 0.0
    assert a.stats["table"]["row_f1"] == 1.0
    assert Repo.get_by!(Result, page_key: "gone").cer == 0.5
  end

  test "import_browser/4 scores table pages' rows too", %{dir: dir} do
    file = Path.join(dir, "bench.json")

    File.write!(
      file,
      Jason.encode!(%{"results" => [%{"spec" => "en_a@x", "text" => "a | b\n1 | 2"}]})
    )

    {:ok, _run, [res]} = Evals.import_browser(file, "browser-x", %{"mode" => "page"})
    assert res.stats.table.row_f1 == 1.0
  end

  test "category_matrix/1 and categories/0 read the latest finished run per pipeline" do
    {:ok, _, _} = Evals.run("t-ev", layout: false, categories: ["en_print"])
    {:ok, whole_page, _} = Evals.run("t-ev", layout: false, categories: ["en_print"])
    {{:ok, with_layout, _}, _} = with_log(fn -> Evals.run("t-ev") end)
    Repo.insert!(%Run{pipeline: "empty", status: "done"})

    assert {pages, rows} = Evals.category_matrix("en_print")
    assert Enum.map(pages, & &1.id) |> Enum.sort() == ["en_a", "en_b"]

    assert [
             %{label: "t-ev (whole page)", run_id: id1, by_page: by_page, mean: mean},
             %{label: "t-ev", run_id: id2}
           ] =
             Enum.sort_by(rows, & &1.label, :desc)

    assert id1 == whole_page.id and id2 == with_layout.id
    assert {+0.0, _} = by_page["en_a"]
    assert is_float(mean)

    assert Evals.categories() == [{"el_print", 1}, {"en_print", 2}]
  end

  test "language/1 covers Greek and Hebrew prefixes" do
    assert Evals.language("el_print") == "Greek, Modern (1453-)"
    assert Evals.language("hebrew_manuscript") == "Hebrew"
    assert Evals.language("he_print") == "Hebrew"
  end
end
