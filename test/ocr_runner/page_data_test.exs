defmodule OcrRunner.PageDataTest do
  @moduledoc """
  Rows stored before submissions were validated: the best-effort cleanup
  (`OcrRunner.PageData`, `mix ocr.clean_page_data`) and the rendering and
  export helpers that must not crash on them.
  """
  use OcrRunner.DataCase, async: true

  alias OcrRunner.{Dataset, Library, PageData, Repo}
  alias OcrRunner.Library.{Item, Page}
  alias OcrRunner.Volunteer.Contribution
  alias OcrRunnerWeb.UI

  # what a vandal could store before validation existed
  @bad_regions [
    %{"bbox" => [0, 0, 10, 10], "label" => "text", "text" => %{"x" => 1}, "order" => 0},
    %{"bbox" => [0, 10, 10, 20], "label" => "text", "text" => "Kept", "order" => "2"},
    %{
      "bbox" => [0, 20, 10, 30],
      "label" => "text",
      "text" => "Also kept",
      "order" => 1,
      "model" => %{"m" => 1},
      "flags" => "x",
      "attempts" => [%{"tier" => [1], "flags" => %{}, "model" => %{}}, "junk"],
      "evil" => true
    },
    %{"bbox" => "everywhere", "label" => "text", "text" => "dropped"},
    %{"bbox" => [0, 0, 1, 1], "label" => ["text"], "text" => "dropped"}
  ]

  @bad_stats %{
    "elapsed_ms" => 1.5,
    "flagged" => %{"n" => 1},
    "runtime" => ["x"],
    "worker" => 7,
    "route" => "evil",
    "evil" => %{"x" => 1},
    "models" => [%{"name" => "glm"}]
  }

  setup do
    item =
      Repo.insert!(%Item{
        id: "item-bad",
        label: "Bad",
        manifest_url: "https://example.org/bad.json",
        route: %{"expected_scripts" => ["latin"], "language" => "English"}
      })

    page =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 0,
        image_service: "https://iiif.example.org/bad",
        width: 100,
        height: 100,
        status: "done",
        pipeline: "volunteer:browser-glm",
        text: "Whole page",
        regions: @bad_regions,
        stats: @bad_stats,
        route: %{"pipeline" => "browser-glm"}
      })

    %{item: item, page: page}
  end

  describe "helpers are total over bad rows" do
    test "reading_text skips non-string texts and odd orders", %{page: page} do
      # (texts of regions the cleanup would drop are still strings: kept)
      assert Library.reading_text(page) == "Kept\n\ndropped\n\ndropped\n\nAlso kept"
      assert Library.reading_text(%{page | regions: "junk", text: nil}) == ""
      assert Library.reading_text(%{page | regions: [7, %{"text" => "x"}]}) == "x"

      assert Library.reading_text(%{page | regions: [%{"text" => %{}}], text: "1\nBody"}) ==
               "Body"
    end

    test "secs, num, flags and in_reading_order" do
      assert UI.secs(1.5) == "0.0s"
      assert UI.secs(1500) == "1.5s"
      assert UI.secs(%{"x" => 1}) == "—"
      assert UI.secs(nil) == "—"
      assert UI.num("x", 1) == "—"
      assert UI.flags(%{"flags" => ["a", 1, %{}]}) == ["a"]
      assert UI.flags("junk") == []

      assert UI.in_reading_order([%{"order" => 5}, 3, %{"order" => "z"}]) ==
               [%{"order" => "z"}, %{"order" => 5}]

      assert UI.in_reading_order(nil) == []
    end

    test "dataset records build", %{item: item, page: page} do
      record = Dataset.record(item, page)
      assert record["text"] =~ "Kept"
      assert length(record["regions"]) == 5
      assert Enum.all?(record["regions"], &(is_nil(&1["model"]) or is_binary(&1["model"])))
      assert Enum.any?(record["regions"], &(&1["bbox"] == [0, 0, 0, 0]))
      assert record["provenance"]["elapsed_ms"] == 2
      assert record["provenance"]["runtime"] == nil
      assert record["provenance"]["models"] == ["glm"]

      odd = %{page | route: nil, stats: "junk", regions: nil}
      assert Dataset.record(%{item | route: "junk"}, odd)["provenance"]["route"] == nil
    end
  end

  describe "sanitize" do
    test "regions: bad fields dropped, unrepairable regions dropped, clean ones untouched" do
      # (non-map entries can't be stored through Ecto, but are dropped too)
      [a, b, c] = PageData.sanitize_regions(@bad_regions ++ ["not a region", 42])
      assert a == %{"bbox" => [0, 0, 10, 10], "label" => "text", "order" => 0}
      assert b == %{"bbox" => [0, 10, 10, 20], "label" => "text", "text" => "Kept", "order" => 2}
      assert c["text"] == "Also kept" and c["order"] == 1
      refute Map.has_key?(c, "model") or Map.has_key?(c, "attempts") or Map.has_key?(c, "evil")

      clean = %{"bbox" => [0, 0, 1, 1], "label" => "text", "text" => nil, "x" => 1}
      assert PageData.sanitize_regions([clean]) == [clean]
      assert PageData.sanitize_regions(nil) == []

      long = %{"bbox" => [0, 0, 1, 1], "label" => "text", "text" => String.duplicate("a", 60_000)}
      assert [%{"text" => t}] = PageData.sanitize_regions([long])
      assert String.length(t) == 50_000
    end

    test "volunteer stats keep only typed allowlisted keys" do
      stats = PageData.sanitize_stats(@bad_stats, "volunteer:browser-glm")
      assert stats == %{"elapsed_ms" => 2, "models" => [%{"name" => "glm"}]}
    end

    test "our own pipeline's stats keep unknown keys but lose bad types" do
      local = %{"elapsed_ms" => 900, "tiers_used" => %{"1" => 3}, "layout_model" => nil}
      assert PageData.sanitize_stats(local, "glm") == local

      stats = PageData.sanitize_stats(Map.put(@bad_stats, "route", %{"a" => 1}), "glm")
      assert stats["evil"] == %{"x" => 1}
      assert stats["route"] == %{"a" => 1}
      refute Map.has_key?(stats, "flagged") or Map.has_key?(stats, "worker")
      assert PageData.sanitize_stats(nil, "glm") == %{}

      assert PageData.sanitize_stats(%{"route" => nil, "worker" => "w"}, "volunteer:x") ==
               %{"route" => nil, "worker" => "w"}
    end

    test "provenance that can't be repaired becomes empty" do
      assert PageData.sanitize_provenance(%{"models" => "x", "read" => 1}) == %{}
      assert PageData.sanitize_provenance(nil) == %{}
    end

    test "display", %{page: page} do
      assert PageData.display(nil) == nil
      shown = PageData.display(page)
      assert length(shown.regions) == 3
      assert shown.stats["elapsed_ms"] == 2
    end
  end

  describe "cleaning stored rows" do
    setup %{page: page} do
      c =
        Repo.insert!(%Contribution{
          page_id: page.id,
          worker: "vandal",
          text: "x",
          regions: @bad_regions,
          provenance: %{"elapsed_ms" => "slow", "runtime" => "ok"}
        })

      clean =
        Repo.insert!(%Page{
          item_id: "item-bad",
          canvas_index: 1,
          status: "done",
          pipeline: "glm",
          regions: [%{"bbox" => [0, 0, 1, 1], "label" => "text", "text" => "fine"}],
          stats: %{"elapsed_ms" => 5}
        })

      %{contribution: c, clean: clean}
    end

    test "clean_stored rewrites only rows that change; dry runs count", ctx do
      assert PageData.clean_stored(dry_run: true) == %{pages: 1, contributions: 1}
      assert Repo.reload!(ctx.page).regions == @bad_regions

      assert PageData.clean_stored(batch: 1) == %{pages: 1, contributions: 1}
      page = Repo.reload!(ctx.page)
      assert length(page.regions) == 3
      assert page.stats == %{"elapsed_ms" => 2, "models" => [%{"name" => "glm"}]}
      assert Repo.reload!(ctx.contribution).provenance == %{"runtime" => "ok"}
      assert Repo.reload!(ctx.clean).updated_at == ctx.clean.updated_at

      # idempotent
      assert PageData.clean_stored() == %{pages: 0, contributions: 0}
    end

    test "mix ocr.clean_page_data", ctx do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      assert %{pages: 1} = Mix.Tasks.Ocr.CleanPageData.run(["--dry-run"])
      assert_received {:mix_shell, :info, ["would change 1 pages and 1 contributions"]}
      assert Repo.reload!(ctx.page).regions == @bad_regions

      assert %{pages: 1} = Mix.Tasks.Ocr.CleanPageData.run([])
      assert_received {:mix_shell, :info, ["changed 1 pages and 1 contributions"]}

      assert_raise Mix.Error, fn -> Mix.Tasks.Ocr.CleanPageData.run(["--bogus"]) end
    end
  end
end
