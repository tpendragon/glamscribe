defmodule GlamScribe.RoutingPolicyTest do
  # approvals write a (temporary) approved table through app env
  use GlamScribe.DataCase, async: false
  alias GlamScribe.{Evals, PageRouter, RoutingPolicy}

  doctest RoutingPolicy

  setup do
    path = Path.join(System.tmp_dir!(), "approved_#{System.unique_integer([:positive])}.json")
    GlamScribe.TestEnv.put_env(:routing_approved, path)
    on_exit(fn -> File.rm(path) end)

    %{path: path}
  end

  defp ids(cats),
    do:
      Evals.pages() |> Enum.filter(&(&1.ground_truth && &1.category in cats)) |> Enum.map(& &1.id)

  # evidence where every page of `cats` has the same CER for a candidate
  @english_attrs %{
    scripts: [:latin],
    material: "printed",
    layout: "simple",
    language: "English",
    has_text: true
  }

  @english_page %{
    "scripts" => ["latin"],
    "material" => "printed",
    "layout" => "simple",
    "has_text" => true
  }

  defp ev(cats, cands),
    do: Map.new(cands, fn {cand, cer} -> {cand, Map.new(ids(cats), &{&1, {cer, 100}})} end)

  defp cell(proposals, id), do: Enum.find(proposals, &(&1.cell.id == id))

  @p1024 %{"mode" => "page", "max_side" => 1024}
  @english ~w(en_print en_pamphlet)

  test "a read that boxes its blocks wins when it's nearly as accurate" do
    plain = %{"mode" => "page", "max_side" => 1540}
    grounding = Map.put(plain, "prompt", "grounding")

    close =
      ev(@english, [
        {{"browser-lighton3-1b", plain}, 0.0105},
        {{"browser-lighton3-1b", grounding}, 0.0136}
      ])

    p = cell(RoutingPolicy.propose(close), "english-print")
    assert p.proposed["read"] == grounding
    assert Enum.any?(p.flags, &(&1 =~ "grounding read (a box per block) preferred"))

    # too far behind: the plain read
    far =
      ev(@english, [
        {{"browser-lighton3-1b", plain}, 0.0105},
        {{"browser-lighton3-1b", grounding}, 0.0251}
      ])

    p = cell(RoutingPolicy.propose(far), "english-print")
    assert p.proposed["read"] == plain
    refute Enum.any?(p.flags, &(&1 =~ "grounding"))

    # the more accurate anyway: no note
    better =
      ev(@english, [
        {{"browser-lighton3-1b", plain}, 0.02},
        {{"browser-lighton3-1b", grounding}, 0.01}
      ])

    p = cell(RoutingPolicy.propose(better), "english-print")
    assert p.proposed["read"] == grounding
    refute Enum.any?(p.flags, &(&1 =~ "grounding"))
  end

  test "with no approved table the defaults route as the hand-made table did" do
    a = %{
      scripts: [:latin],
      material: "printed",
      layout: "simple",
      language: "English",
      has_text: true
    }

    assert RoutingPolicy.choose(a, :accurate) == {"chandra-page", "English print", nil}

    assert {"browser-lighton3-1b", "English print (LightOn 3 1B in a browser)", @p1024} =
             RoutingPolicy.choose(a, :volunteer)
  end

  test "the checked-in table: seeded cells match their defaults, approved ones carry evidence" do
    # the shipped table, not the tests' fixture
    Application.put_env(
      :glam_scribe,
      :routing_approved,
      Path.expand("../../priv/routing/approved.json", __DIR__)
    )

    table = RoutingPolicy.approved()

    for c <- RoutingPolicy.cells(), entry = table[c.id] || c.default do
      if String.starts_with?(entry["approved_by"] || "seed", "seed") do
        keys = ~w(accurate volunteer read)
        assert Map.take(entry, keys) == Map.take(c.default, keys), c.id
      else
        assert %{"pages" => pages} = entry["evidence"], c.id
        assert pages > 0 and is_binary(entry["accurate"]) and is_binary(entry["volunteer"]), c.id
      end
    end

    # approved 2026-11-29: browser Nemotron reads monotonic Greek for volunteers
    assert %{"volunteer" => "browser-nemotron", "accurate" => "nemotron-page"} =
             table["greek-monotonic"]

    # approved 2026-12-02: Kraken in a browser for Hebrew and medieval vernacular
    # manuscripts, Hebrew print; its read setting recorded for the accurate pick too
    for cell <- ~w(hebrew-manuscript hebrew-print manuscript) do
      assert %{"accurate" => "browser-kraken-ppocr", "volunteer" => "browser-kraken-ppocr"} =
               table[cell]

      assert table[cell]["accurate_read"] == %{"mode" => "page", "max_side" => 2000}
    end

    # approved 2026-12-04: LightOn reads English and Spanish print with its
    # "grounding" prompt (a box per block); not where the bench found it worse
    for cell <- ~w(english-print spanish-print),
        do: assert(table[cell]["read"]["prompt"] == "grounding")

    for cell <- ~w(cyrillic-print latin-manuscript table spanish-table),
        do: refute(Map.has_key?(table[cell]["read"], "prompt"))

    # and a page routed there is read so
    print = %{
      "scripts" => ["latin"],
      "material" => "printed",
      "layout" => "simple",
      "has_text" => true,
      "rotate" => 0
    }

    assert %{pipeline: "browser-lighton3-1b", read: %{prompt: "grounding", mode: "page"}} =
             GlamScribe.PageRouter.decide(print, nil, :volunteer, "English")

    refute GlamScribe.PageRouter.decide(print, nil, :volunteer, "Russian")[:read][:prompt]
  end

  test "proposes the lowest cer_w for accurate, a browser model only within the bar" do
    e =
      ev(@english, [
        {{"chandra-page", nil}, 0.02},
        {{"nemotron-page", nil}, 0.05},
        {{"browser-lighton3-1b", @p1024}, 0.026}
      ])

    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["accurate"] == "chandra-page" and p.proposed["accurate_cer_w"] == 0.02
    assert is_nil(p.proposed["accurate_read"])
    assert p.proposed["volunteer"] == "browser-lighton3-1b" and p.proposed["read"] == @p1024
    refute p.changed?

    # 0.035 is more than 0.01 behind, but volunteers read in browsers only:
    # they still get the most accurate browser read, and the flags say so
    e =
      ev(@english, [
        {{"chandra-page", nil}, 0.02},
        {{"browser-lighton3-1b", @p1024}, 0.035},
        {{"browser-kraken-ppocr", @p1024}, 0.05}
      ])

    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["volunteer"] == "browser-lighton3-1b" and p.proposed["read"] == @p1024
    refute p.proposed["volunteer_near?"]

    assert "no browser read is near chandra-page (0.02): volunteers get the most accurate, browser-lighton3-1b at 0.035" in p.flags

    # no browser read measured at all: the native pick stands in the table,
    # and volunteers get its browser copy (`choose/2`)
    p =
      cell(RoutingPolicy.propose(ev(@english, [{{"chandra-page", nil}, 0.02}])), "english-print")

    assert p.proposed["volunteer"] == "chandra-page"
    assert "no browser read measured: volunteers get browser-chandra2" in p.flags
  end

  test "a browser read within 0.005 of the best native one is the accurate pick too" do
    # 0.02 + 0.005: on the line counts (cer_w and the cutoff are both rounded)
    e = ev(@english, [{{"chandra-page", nil}, 0.02}, {{"browser-lighton3-1b", @p1024}, 0.025}])
    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["accurate"] == "browser-lighton3-1b"
    assert p.proposed["accurate_read"] == @p1024 and p.proposed["accurate_cer_w"] == 0.025
    assert p.proposed["volunteer"] == "browser-lighton3-1b"
    refute Enum.any?(p.flags, &(&1 =~ "no browser read"))

    # the best overall is a browser read: it's the accurate pick, with no native evidence at all
    e = ev(@english, [{{"browser-kraken-ppocr", @p1024}, 0.01}])
    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.native == [] and p.proposed["accurate"] == "browser-kraken-ppocr"
    assert p.proposed["volunteer"] == "browser-kraken-ppocr"
  end

  test "the browser copy of the best native model gets a wider margin" do
    p2048 = %{"mode" => "page", "max_side" => 2048}
    p2600 = %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}

    # Nemotron in a browser, 0.016 behind native Nemotron: within twice the bar
    e = ev(@english, [{{"nemotron-page", nil}, 0.012}, {{"browser-nemotron", p2048}, 0.028}])
    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["accurate"] == "nemotron-page"
    assert p.proposed["volunteer"] == "browser-nemotron" and p.proposed["read"] == p2048

    assert "browser-nemotron (the browser copy of nemotron-page) let in on a wider margin: 0.028 vs 0.012" in p.flags

    # another browser model that far behind isn't let in on the margin (it's
    # only there as the most accurate browser read)
    e = ev(@english, [{{"nemotron-page", nil}, 0.012}, {{"browser-chandra2", p2600}, 0.028}])
    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["volunteer"] == "browser-chandra2" and not p.proposed["volunteer_near?"]

    # for the accurate pick the copy may be up to the bar behind (another model: 0.005)
    e =
      ev(@english, [
        {{"chandra-page", nil}, 0.02},
        {{"browser-chandra2", p2600}, 0.029},
        {{"browser-lighton3-1b", @p1024}, 0.027}
      ])

    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["accurate"] == "browser-chandra2" and p.proposed["accurate_read"] == p2600
    assert Enum.any?(p.flags, &(&1 =~ "let in on a wider margin: 0.029 vs 0.02"))
    assert RoutingPolicy.same_model("chandra-page") == "browser-chandra2"
    assert RoutingPolicy.same_model("tesseract") == nil
  end

  test "of the browser reads that clear the bar, the cheapest within 0.005 of the best wins" do
    p2600 = %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}

    # Chandra 2 is best by 0.003: the 1B (more volunteers can run it) is as good
    e =
      ev(@english, [
        {{"chandra-page", nil}, 0.0045},
        {{"browser-chandra2", p2600}, 0.0024},
        {{"browser-lighton3-1b", @p1024}, 0.0051},
        {{"browser-lighton3-1b", %{"mode" => "page", "max_side" => 1540}}, 0.0079}
      ])

    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["volunteer"] == "browser-lighton3-1b" and p.proposed["read"] == @p1024
    assert p.proposed["volunteer_cer_w"] == 0.0051
    assert Enum.any?(p.flags, &(&1 =~ "preferred to the slightly more accurate browser-chandra2"))

    # more than 0.005 behind: the more accurate model keeps it, no note
    e =
      ev(@english, [
        {{"chandra-page", nil}, 0.01},
        {{"browser-chandra2", p2600}, 0.002},
        {{"browser-lighton3-1b", @p1024}, 0.008}
      ])

    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["volunteer"] == "browser-chandra2" and p.proposed["read"] == p2600
    refute Enum.any?(p.flags, &(&1 =~ "preferred to"))

    # the cheaper one must still clear the bar against the accurate pick
    e =
      ev(@english, [
        {{"chandra-page", nil}, 0.001},
        {{"browser-chandra2", p2600}, 0.008},
        {{"browser-lighton3-1b", @p1024}, 0.0115}
      ])

    assert cell(RoutingPolicy.propose(e), "english-print").proposed["volunteer"] ==
             "browser-chandra2"
  end

  test "a tie goes to the cheaper model, and the note says they're equal" do
    p2600 = %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}

    e =
      ev(@english, [
        {{"chandra-page", nil}, 0.005},
        {{"browser-chandra2", p2600}, 0.004},
        {{"browser-lighton3-4b", @p1024}, 0.004}
      ])

    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["volunteer"] == "browser-lighton3-4b"
    assert Enum.any?(p.flags, &(&1 =~ "preferred to the equally accurate browser-chandra2"))
  end

  test "browser_cost/1 ranks the models by how many volunteers can run them" do
    assert Enum.sort_by(
             ~w(browser-chandra2 browser-lighton3-1b browser-nemotron browser-lighton3-4b
                browser-kraken-ppocr),
             &RoutingPolicy.browser_cost/1
           ) ==
             ~w(browser-kraken-ppocr browser-nemotron browser-lighton3-1b browser-lighton3-4b
                browser-chandra2)

    assert RoutingPolicy.browser_cost("browser-new") >
             RoutingPolicy.browser_cost("browser-chandra2")
  end

  test "only pipelines measured on every page compete; thin or close evidence is flagged" do
    [first | _] = ids(@english)

    e =
      ev(@english, [{{"chandra-page", nil}, 0.03}, {{"lighton4b", nil}, 0.035}])
      |> Map.put({"nemotron-page", nil}, %{first => {0.0, 100}})

    p = cell(RoutingPolicy.propose(e), "english-print")
    assert p.proposed["accurate"] == "chandra-page"
    refute Enum.any?(p.native, &(&1.candidate == {"nemotron-page", nil}))
    assert "the two most accurate are within 0.01 of each other" in p.flags

    # a cell with only two eval pages is flagged as thin
    two =
      Evals.pages()
      |> Enum.filter(&(&1.category == "he_print" and &1.ground_truth))
      |> Enum.take(2)

    thin_ev = Map.new([{{"chandra-page", nil}, Map.new(two, &{&1.id, {0.05, 100}})}])
    others = Enum.reject(Evals.pages(), &(&1.category == "he_print"))
    hebrew = cell(RoutingPolicy.propose(thin_ev, two ++ others), "hebrew-print")

    assert Enum.any?(hebrew.flags, &(&1 =~ "only 2 eval page"))

    # one page with most of the text is called out
    [big | rest] = ids(@english)

    lopsided = %{
      {"chandra-page", nil} =>
        Map.new([{big, {0.02, 10_000}} | Enum.map(rest, &{&1, {0.02, 100}})])
    }

    flags = cell(RoutingPolicy.propose(lopsided), "english-print").flags
    share = round(100 * 10_000 / (10_000 + 100 * length(rest)))
    assert Enum.any?(flags, &(&1 =~ "#{big} is #{share}% of these pages' text"))
    refute Enum.any?(cell(RoutingPolicy.propose(e), "english-print").flags, &(&1 =~ "% of these"))

    none = cell(RoutingPolicy.propose(%{}), "cjk-other")
    assert is_nil(none.proposed) and not none.changed?
  end

  test "Greek evidence splits by the eval pages' catalog orthography" do
    e = ev(~w(el_print), [{{"nemotron-page", nil}, 0.01}, {{"chandra-page", nil}, 0.03}])
    proposals = RoutingPolicy.propose(e)
    mono = cell(proposals, "greek-monotonic")
    poly = cell(proposals, "greek-polytonic")

    # every Greek eval page is evidence for exactly one of them
    assert mono.pages + poly.pages == length(ids(~w(el_print)))
    assert mono.pages > 0 and poly.pages > 0
    assert mono.proposed["accurate"] == "nemotron-page"
  end

  test "approving a proposal records it in the database and the router uses it at once",
       %{path: path} do
    p2600 = %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}
    e = ev(@english, [{{"chandra-page", nil}, 0.02}, {{"browser-chandra2", p2600}, 0.021}])
    proposals = RoutingPolicy.propose(e)
    assert cell(proposals, "english-print").changed?

    # only the named, changed cells
    assert RoutingPolicy.approve(["hebrew-print"], "test", proposals) == []
    assert RoutingPolicy.history("hebrew-print") == []
    assert RoutingPolicy.approve(["english-print"], "test", proposals) == ["english-print"]

    # a database row with its evidence; nothing is written to disk
    refute File.exists?(path)
    [row] = RoutingPolicy.history("english-print")
    assert row.volunteer == "browser-chandra2" and row.approved_by == "test"

    assert row.evidence["accurate_cer_w"] == 0.021 and
             row.evidence["pages"] == length(ids(@english))

    assert RoutingPolicy.approved()["english-print"]["approved_by"] == "test"

    assert RoutingPolicy.choose(@english_attrs, :volunteer) ==
             {"browser-chandra2", "English print (Chandra 2 in a browser, 2.6 MP)", p2600}

    r = PageRouter.decide(@english_page, nil, :volunteer, "English")
    assert r.pipeline == "browser-chandra2" and r.read.max_pixels == 2_600_000

    # and the proposal now agrees with what's approved
    refute cell(RoutingPolicy.propose(e), "english-print").changed?
  end

  test "pages sorted before an approval, not yet read, follow it" do
    item = GlamScribe.LibraryFixtures.item!(pages: 0)

    sorted =
      @english_page
      |> PageRouter.decide(nil, :volunteer, "English")
      |> Evals.json_safe()
      |> Map.put("routed_by", "tab")

    page =
      GlamScribe.Repo.insert!(%GlamScribe.Library.Page{
        item_id: item.id,
        canvas_index: 0,
        status: "offered",
        route: sorted
      })

    refute sorted["pipeline"] == "browser-chandra2"

    p2600 = %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}
    e = ev(@english, [{{"chandra-page", nil}, 0.02}, {{"browser-chandra2", p2600}, 0.021}])
    RoutingPolicy.approve(["english-print"], "test", RoutingPolicy.propose(e))

    route = GlamScribe.Repo.reload!(page).route
    assert route["pipeline"] == "browser-chandra2"
    assert route["read"]["max_pixels"] == 2_600_000
    assert route["routed_by"] == "tab"
  end

  test "an approved native model reaches volunteers as its browser copy" do
    # no browser read measured: the table keeps native Chandra
    e = ev(@english, [{{"chandra-page", nil}, 0.02}])
    RoutingPolicy.approve(["english-print"], "test", RoutingPolicy.propose(e))
    assert RoutingPolicy.approved()["english-print"]["volunteer"] == "chandra-page"

    read = RoutingPolicy.usual_read("browser-chandra2")

    assert {"browser-chandra2", "English print (Chandra 2 in a browser" <> _, ^read} =
             RoutingPolicy.choose(@english_attrs, :volunteer)

    assert {"chandra-page", "English print", nil} =
             RoutingPolicy.choose(@english_attrs, :accurate)
  end

  test "an approved read with a token limit reaches the route and its reason" do
    read = %{"mode" => "page", "max_side" => 1540, "max_new_tokens" => 8192}

    GlamScribe.Repo.insert!(%GlamScribe.Routing.Approval{
      cell_id: "spanish-table",
      accurate: "chandra-page",
      volunteer: "browser-lighton3-1b",
      read: read,
      approved_by: "test"
    })

    RoutingPolicy.invalidate()

    c = %{
      "scripts" => ["latin"],
      "material" => "printed",
      "layout" => "table_or_toc",
      "has_text" => true,
      "table_kind" => "table"
    }

    r = PageRouter.decide(c, nil, :volunteer, "Spanish")
    assert r.pipeline == "browser-lighton3-1b"
    assert r.read == %{mode: "page", max_side: 1540, max_new_tokens: 8192}
    assert r.reason =~ "1540 px, up to 8192 tokens"
  end

  test "an approved read without DRY reaches the route and its reason" do
    read = %{"mode" => "page", "max_side" => 2000, "max_new_tokens" => 8192, "dry" => false}

    GlamScribe.Repo.insert!(%GlamScribe.Routing.Approval{
      cell_id: "spanish-table",
      accurate: "browser-chandra2",
      accurate_read: read,
      volunteer: "browser-chandra2",
      read: read,
      approved_by: "test"
    })

    RoutingPolicy.invalidate()

    c = %{
      "scripts" => ["latin"],
      "material" => "printed",
      "layout" => "table_or_toc",
      "has_text" => true,
      "table_kind" => "table"
    }

    r = PageRouter.decide(c, nil, :volunteer, "Spanish")
    assert r.read == %{mode: "page", max_side: 2000, max_new_tokens: 8192, dry: false}
    assert r.reason =~ "2000 px, up to 8192 tokens, without the repetition penalty"
  end

  test "the DRY-off Chandra bench is registered beside the DRY one" do
    reads =
      for %{pipeline: "browser-chandra2", read: %{"max_side" => 2000} = r} <-
            RoutingPolicy.browser_benches(),
          do: r["dry"]

    assert Enum.sort(reads) == [false, nil]
  end

  test "an approved browser accurate pick routes with its own read" do
    read = %{"mode" => "page", "max_side" => 2000}
    e = ev(~w(he_print), [{{"chandra-page", nil}, 0.08}, {{"browser-kraken-ppocr", read}, 0.04}])

    assert RoutingPolicy.approve(["hebrew-print"], "test", RoutingPolicy.propose(e)) == [
             "hebrew-print"
           ]

    assert [%{accurate: "browser-kraken-ppocr", accurate_read: ^read}] =
             RoutingPolicy.history("hebrew-print")

    a = %{scripts: [:hebrew], material: "printed", layout: "simple", has_text: true}

    assert RoutingPolicy.choose(a, :accurate) ==
             {"browser-kraken-ppocr", "Hebrew print (Kraken PP-OCRv6 in a browser, 2000 px)",
              read}

    assert RoutingPolicy.choose(a, :volunteer) == RoutingPolicy.choose(a, :accurate)
  end

  test "with no eval runs nothing is proposed or approved" do
    assert RoutingPolicy.approve(:all, "test") == []
    assert GlamScribe.Repo.aggregate(GlamScribe.Routing.Approval, :count) == 0
  end

  test "export writes the choices in force as a baseline file, which then reads back", %{
    path: path
  } do
    p2600 = %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}
    e = ev(@english, [{{"chandra-page", nil}, 0.02}, {{"browser-chandra2", p2600}, 0.021}])
    RoutingPolicy.approve(["english-print"], "test", RoutingPolicy.propose(e))
    :ok = RoutingPolicy.export(path)

    cells = (path |> File.read!() |> Jason.decode!())["cells"]
    assert cells["english-print"]["volunteer"] == "browser-chandra2"
    # in match order, every cell present
    assert Map.keys(cells) |> Enum.sort() ==
             RoutingPolicy.cells() |> Enum.map(& &1.id) |> Enum.sort()
  end

  test "browser benches import as eval runs and count as evidence" do
    [page] = ids(~w(ru_print)) |> Enum.take(1)
    gt = Evals.pages() |> Enum.find(&(&1.id == page))
    file = Path.join(System.tmp_dir!(), "bench_#{System.unique_integer([:positive])}.json")

    File.write!(
      file,
      Jason.encode!(%{
        "results" => [%{"spec" => page, "text" => gt.ground_truth, "elapsed_ms" => 1000}]
      })
    )

    on_exit(fn -> File.rm(file) end)

    read = %{"mode" => "page", "max_side" => 1540}
    {:ok, run, [res]} = Evals.import_browser(file, "browser-lighton3-1b", read)
    assert run.status == "done" and run.config["browser"] and run.config["read"] == read
    assert res.cer == 0.0 and res.page_key == page

    assert %{^page => {+0.0, _}} = RoutingPolicy.evidence()[{"browser-lighton3-1b", read}]
  end

  test "a browser bench's raw output is what's cleaned and scored" do
    [page] = ids(~w(el_print)) |> Enum.take(1)
    gt = Evals.pages() |> Enum.find(&(&1.id == page))
    file = Path.join(System.tmp_dir!(), "bench_#{System.unique_integer([:positive])}.json")
    raw = "<x_0.1><y_0.1>#{gt.ground_truth}<x_0.9><y_0.9><class_Text>"

    # `text` as an older runner cleaned it (wrongly, here); `raw` wins
    File.write!(
      file,
      Jason.encode!(%{"results" => [%{"spec" => page, "text" => "", "raw" => raw}]})
    )

    on_exit(fn -> File.rm(file) end)

    {:ok, _, [res]} =
      Evals.import_browser(file, "browser-nemotron", %{"mode" => "page", "max_side" => 2048})

    assert res.cer < 0.01

    # Nemotron's own block is the region the eval page draws, in page pixels
    assert [%{"label" => "text", "bbox" => [x0, y0, x1, y1]}] = res.regions
    assert {round(x0), round(y1)} == {round(0.1 * gt.width), round(0.9 * gt.height)}
    assert y0 < y1 and x0 < x1
  end

  test "only runs marked INVALID (upper case) are left out of the evidence" do
    [page] = ids(~w(el_print)) |> Enum.take(1)

    run = fn notes, cer ->
      r = GlamScribe.Repo.insert!(%Evals.Run{pipeline: "tesseract", notes: notes, status: "done"})

      GlamScribe.Repo.insert!(%Evals.Result{
        eval_run_id: r.id,
        page_key: page,
        category: "el_print",
        cer: cer,
        output: "",
        stats: %{"ref_chars" => 100}
      })
    end

    run.("a rerun of invalid run 159", 0.1)
    run.("INVALID: the server was down", 1.0)

    # the later run is INVALID, so the rerun (whose note says "invalid") counts
    assert %{^page => {0.1, 100}} = RoutingPolicy.evidence()[{"tesseract", nil}]
  end

  test "pages no cell claims are routed as unclassified" do
    a = %{scripts: [], material: "none", layout: "simple", language: nil, has_text: true}
    assert RoutingPolicy.choose(a, :accurate) == {"chandra-page", "Unclassified", nil}
  end

  test "a browser pipeline in the table names itself in the route's reason", %{path: path} do
    print = %{scripts: [:latin], material: "printed", layout: "simple", has_text: true}

    for {p, label} <- [
          {"browser-nemotron", "Nemotron Parse"},
          {"browser-kraken-ppocr", "Kraken PP-OCRv6"},
          {"browser-new", "browser-new"}
        ] do
      File.write!(path, Jason.encode!(%{"cells" => %{"print" => %{"volunteer" => p}}}))
      assert {^p, reason, nil} = RoutingPolicy.choose(print, :volunteer)
      assert reason == "Print (#{label} in a browser)"
    end
  end

  test "the table is cached per node for :routing_cache_ms", %{path: path} do
    Application.put_env(:glam_scribe, :routing_cache_ms, 60_000)

    on_exit(fn ->
      Application.put_env(:glam_scribe, :routing_cache_ms, 0)
      RoutingPolicy.invalidate()
    end)

    RoutingPolicy.invalidate()
    File.write!(path, Jason.encode!(%{"cells" => %{"print" => %{"accurate" => "ovis"}}}))
    assert RoutingPolicy.approved()["print"]["accurate"] == "ovis"
    File.write!(path, Jason.encode!(%{"cells" => %{}}))
    assert RoutingPolicy.approved()["print"]["accurate"] == "ovis"
    RoutingPolicy.invalidate()
    assert RoutingPolicy.approved()["print"] == nil
  end

  test "runs of pipelines nothing routes to are not evidence" do
    [page] = ids(~w(el_print)) |> Enum.take(1)
    r = GlamScribe.Repo.insert!(%Evals.Run{pipeline: "retired-model", status: "done"})

    GlamScribe.Repo.insert!(%Evals.Result{
      eval_run_id: r.id,
      page_key: page,
      category: "el_print",
      cer: 0.1,
      output: ""
    })

    refute Enum.any?(Map.keys(RoutingPolicy.evidence()), &match?({"retired-model", _}, &1))
  end

  test "every browser bench file is checked in" do
    for %{pipeline: p, files: files} <- RoutingPolicy.browser_benches(), f <- files do
      assert p in GlamScribe.Models.browser_pipelines(), p
      assert File.regular?(Path.join(GlamScribe.Paths.source_root(), f)), f
    end
  end

  test "browser imports of other models carry no regions (the bench runs no layout)" do
    [page] = ids(~w(el_print)) |> Enum.take(1)
    gt = Evals.pages() |> Enum.find(&(&1.id == page))
    assert Evals.browser_regions("browser-lighton3-1b", "anything", gt) == []
  end
end
