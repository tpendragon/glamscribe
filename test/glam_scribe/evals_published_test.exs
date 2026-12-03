defmodule GlamScribe.EvalsPublishedTest do
  @moduledoc """
  `evals/published/`: per routing candidate, the newest result on every page
  (`GlamScribe.Evals.Published`), loaded into production on each deploy.
  """
  # app env (the folders): not async
  use GlamScribe.DataCase, async: false

  import GlamScribe.TaskHelpers, only: [capture_shell: 0, shell_text: 0]
  alias GlamScribe.Evals.{Published, Records, Result, Run}
  alias GlamScribe.{Release, RoutingPolicy, TestEnv}

  @moduletag :capture_log

  setup do
    base = Path.join(System.tmp_dir!(), "published_#{System.unique_integer([:positive])}")
    runs = Path.join(base, "runs")
    pub = Path.join(base, "published")
    File.mkdir_p!(runs)
    on_exit(fn -> File.rm_rf!(base) end)
    %{runs: runs, pub: pub}
  end

  defp page(id, cer, cat \\ "en_print"),
    do: %{
      "page" => id,
      "category" => cat,
      "cer" => cer,
      "wer" => cer,
      "bow_f1" => 1 - cer,
      "elapsed_ms" => 1000,
      "stats" => %{"ref_chars" => 100}
    }

  defp run(dir, id, at, pipeline, pages, extra \\ %{}) do
    r =
      Map.merge(
        %{
          "id" => id,
          "pipeline" => pipeline,
          "at" => at,
          "notes" => "run #{id}",
          "config" => %{"layout" => true},
          "summary" => %{},
          "pages" => pages
        },
        extra
      )

    File.write!(Path.join(dir, "#{id}_#{pipeline}.json"), Jason.encode!(r))
  end

  defp history(dir) do
    # chandra-page measured natively by two builds: they merge, later wins per page
    run(dir, 1, "2026-11-01T10:00:00", "chandra-page", [page("a", 0.5), page("b", 0.4)])
    run(dir, 2, "2026-11-02T10:00:00", "chandra-page-gguf-q8", [page("a", 0.2)])
    # a later run marked INVALID is left out
    run(dir, 3, "2026-11-03T10:00:00", "chandra-page-gguf-q8", [page("b", 0.9)], %{
      "notes" => "INVALID: wrong prompt"
    })

    # a browser model at two read settings: two records
    for {id, side, cer} <- [{4, 1024, 0.3}, {5, 1540, 0.1}] do
      run(dir, id, "2026-11-04T10:00:00", "browser-lighton3-1b", [page("a", cer)], %{
        "config" => %{"browser" => true, "read" => %{"mode" => "page", "max_side" => side}}
      })
    end

    # unrouted models still publish (the evals page shows them), per layout setting
    run(dir, 6, "2026-11-05T10:00:00", "qwen35-4b-gguf>chandra-gguf", [page("a", 0.6)], %{
      "config" => %{"categories" => ["en_print"]}
    })

    run(dir, 7, "2026-11-05T11:00:00", "glm", [page("a", 0.7)], %{
      "config" => %{"layout" => false}
    })
  end

  test "folds the history into one record per model and read setting", %{runs: runs, pub: pub} do
    history(runs)
    assert Published.publish(runs, pub) == 5

    assert pub |> File.ls!() |> Enum.sort() == [
             "browser-lighton3-1b__max_side-1024_mode-page.json",
             "browser-lighton3-1b__max_side-1540_mode-page.json",
             "chandra-page-gguf-q8.json",
             "glm__nolayout.json",
             "qwen35-4b-gguf+chandra-gguf.json"
           ]

    chandra = Path.join(pub, "chandra-page-gguf-q8.json") |> File.read!() |> Jason.decode!()
    # a from the later build, b kept from the earlier one, the INVALID run ignored
    assert Enum.map(chandra["pages"], &{&1["page"], &1["cer"]}) == [{"a", 0.2}, {"b", 0.4}]
    assert chandra["config"]["runs"] == ["1_chandra-page.json", "2_chandra-page-gguf-q8.json"]
    assert chandra["summary"]["overall"]["pages"] == 2

    qwen = Path.join(pub, "qwen35-4b-gguf+chandra-gguf.json") |> File.read!() |> Jason.decode!()
    refute Map.has_key?(qwen["config"], "categories")

    # publishing again replaces the folder's contents
    File.write!(Path.join(pub, "stale.json"), "{}")
    assert Published.publish(runs, pub) == 5
    refute File.exists?(Path.join(pub, "stale.json"))
  end

  test "pages keep their output, except gold pages", %{runs: runs} do
    with_text = fn id -> Map.put(page(id, 0.1), "output", "text of #{id}") end
    run(runs, 1, "2026-11-01T10:00:00", "tesseract", [with_text.("a"), with_text.("g")])

    records =
      for f <- Path.wildcard(Path.join(runs, "*.json")),
          do: {Path.basename(f), f |> File.read!() |> Jason.decode!()}

    [{_, r}] = records |> Published.build(MapSet.new(["g"])) |> Map.to_list()
    assert Enum.map(r["pages"], &{&1["page"], &1["output"]}) == [{"a", "text of a"}, {"g", nil}]

    # loaded, the page's text is there to show
    Records.insert(r, %{})
    assert Repo.get_by!(Result, page_key: "a").output == "text of a"
    assert Repo.get_by!(Result, page_key: "g").output == nil
  end

  test "the published records give the routing the same evidence as the whole history",
       %{runs: runs, pub: pub} do
    history(runs)
    Published.publish(runs, pub)

    Records.load(runs)
    whole = RoutingPolicy.evidence()

    Repo.delete_all(Run)
    Published.load(pub)
    assert RoutingPolicy.evidence() == whole
    assert whole[{"chandra-page", nil}] == %{"a" => {0.2, 100}, "b" => {0.4, 100}}
  end

  test "loading replaces changed files, drops unpublished ones and keeps other runs",
       %{runs: runs, pub: pub} do
    history(runs)
    Published.publish(runs, pub)
    own = Repo.insert!(%Run{pipeline: "tesseract", status: "done"})

    assert Published.load(pub) == %{loaded: 5, unchanged: 0, removed: 0}
    assert Published.load(pub) == %{loaded: 0, unchanged: 5, removed: 0}

    # a newer chandra run and the glm record withdrawn
    run(runs, 8, "2026-11-09T10:00:00", "chandra-page-gguf-q8", [page("b", 0.1)])
    File.rm!(Path.join(runs, "7_glm.json"))
    Published.publish(runs, pub)

    assert Published.load(pub) == %{loaded: 1, unchanged: 3, removed: 1}
    refute Repo.get_by(Run, pipeline: "glm")
    assert Repo.get!(Run, own.id)

    [chandra] = Repo.all(from r in Run, where: r.pipeline == "chandra-page-gguf-q8")
    assert chandra.config["published_from"] == "chandra-page-gguf-q8.json"
    assert Repo.get_by!(Result, eval_run_id: chandra.id, page_key: "b").cer == 0.1
  end

  test "mix ocr.evals.publish and the release's load_evals use the configured folders",
       %{runs: runs, pub: pub} do
    capture_shell()
    history(runs)
    TestEnv.put_env(:eval_runs_dir, runs)
    TestEnv.put_env(:eval_published_dir, pub)

    Mix.Tasks.Ocr.Evals.Publish.run([])
    assert shell_text() =~ "published 5 eval records to #{pub}"

    assert Release.load_evals() == %{loaded: 5, unchanged: 0, removed: 0}
  end

  test "the default folder is the eval set's published/" do
    TestEnv.delete_env(:eval_published_dir)
    assert Published.dir() == Path.join(GlamScribe.Evals.eval_dir(), "published")
  end
end
