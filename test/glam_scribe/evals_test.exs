defmodule GlamScribe.EvalsTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Evals

  describe "hints/1" do
    test "category prefixes map to scripts and direction" do
      cases = %{
        "el_print" => {[:greek], "ltr"},
        "greek_x" => {[:greek], "ltr"},
        "he_print" => {[:hebrew], "rtl"},
        "yi_print" => {[:hebrew], "rtl"},
        "geniza" => {[:hebrew], "rtl"},
        "geniza_partial" => {[:hebrew], "rtl"},
        "latin_x" => {[:latin], "ltr"},
        "zh_toc" => {[:han], "ltr"},
        "en_print" => {[:latin], "ltr"},
        "en_handwriting" => {[:latin], "ltr"},
        "ru_print" => {[:cyrillic], "ltr"},
        "ja_woodblock" => {[:han, :kana], "vertical_rtl"},
        "ar_manuscript" => {[:arabic], "rtl"},
        "ur_print" => {[:arabic], "rtl"},
        "es_poster" => {[:latin], "ltr"},
        "eu_print" => {[:latin], "ltr"},
        "fa_print" => {[:arabic], "rtl"},
        "ko_print" => {[:hangul, :han], "ltr"}
      }

      for {cat, {scripts, dir}} <- cases do
        assert Evals.hints(cat) == %{expected_scripts: scripts, direction: dir}, cat
      end
    end

    test "a category's fallback catalog language (pages normally carry their own)" do
      assert Evals.language("fa_print") == "Persian"
      assert Evals.language("ko_print") == "Korean"
      assert Evals.language("table_en") == "English"
      assert Evals.language("eu_print") == nil
    end

    test "medieval categories resolve by language" do
      assert Evals.hints("med_latin").expected_scripts == [:latin]
      assert Evals.hints("med_enm").expected_scripts == [:latin]
      assert Evals.hints("med_greek").expected_scripts == [:greek]
      assert Evals.hints("med_hebrew") == %{expected_scripts: [:hebrew], direction: "rtl"}
      assert Evals.hints("med_arabic").expected_scripts == [:arabic]
    end

    test "table categories take their language's hints; visual gets none" do
      assert Evals.hints("table_es") == Evals.hints("es")
      assert Evals.hints("table_zh") == %{expected_scripts: [:han], direction: "ltr"}
      assert Evals.hints("visual") == %{}
      assert Evals.hints("unknown") == %{}
    end

    test "every category in evals/pages*.json gets expected_scripts unless visual" do
      cats = Evals.pages() |> Enum.map(& &1.category) |> Enum.uniq()
      assert cats != []

      for c <- cats, c != "visual" do
        h = Evals.hints(c)
        assert [_ | _] = h[:expected_scripts], "category #{c} has no expected_scripts"
        assert h[:direction] in ~w(ltr rtl vertical_rtl), c
      end
    end
  end

  describe "routes/0 (where the router sends each category today)" do
    setup do: %{routes: Evals.routes()}

    # which pipelines, not how many pages (eval pages get added)
    defp picks(r, cat, profile), do: r[cat][profile] |> Enum.map(&elem(&1, 0))

    test "volunteers get browser models only; the accurate profile keeps native ones", %{
      routes: r
    } do
      assert picks(r, "en_print", :volunteer) == ["browser-chandra2"]
      assert picks(r, "en_print", :accurate) == ["chandra-page"]
      assert picks(r, "ru_print", :volunteer) == ["browser-lighton3-1b"]
      # approved for native models: their browser copy, or browser Chandra 2
      assert picks(r, "en_handwriting", :volunteer) == ["browser-chandra2"]
      assert picks(r, "geniza", :volunteer) == ["browser-chandra2"]
      assert picks(r, "geniza", :accurate) == ["genizah-v21b"]
      assert picks(r, "visual", :volunteer) == ["none"]
    end

    test "Chinese tables vs tables of contents", %{routes: r} do
      assert picks(r, "table_zh", :volunteer) == ["browser-lighton3-4b"]
      assert picks(r, "table_zh", :accurate) == ["chandra-page"]
      # approved 2026-11-29
      assert picks(r, "zh_toc", :volunteer) == ["browser-chandra2"]
      assert picks(r, "zh_toc", :accurate) == ["chandra-page"]
    end

    test "every eval category is covered, and catalogue languages are set", %{routes: r} do
      cats = Evals.pages() |> Enum.map(& &1.category) |> Enum.uniq()
      assert Enum.sort(Map.keys(r)) == Enum.sort(cats)
      assert Evals.language("table_es") == "Spanish"
      assert Evals.language("med_latin") == "Latin"
      assert Evals.language("visual") == nil
    end
  end

  describe "summarize/1" do
    defp res(cat, cer, opts) do
      %{
        category: cat,
        cer: cer,
        wer: Keyword.get(opts, :wer, cer),
        bow_f1: Keyword.get(opts, :bow_f1, 1.0 - cer),
        elapsed_ms: Keyword.get(opts, :ms, 1000),
        stats: Keyword.get(opts, :stats, %{})
      }
    end

    test "aggregates overall and per category" do
      rs = [
        res("en", 0.1, stats: %{ref_chars: 100}, ms: 2000),
        res("en", 0.3, stats: %{"ref_chars" => 300}, ms: 4000),
        res("ru", 0.5, stats: %{ref_chars: 0})
      ]

      s = Evals.summarize(rs)
      o = s["overall"]
      assert o["pages"] == 3
      assert o["cer"] == 0.3
      assert o["wer"] == 0.3
      assert o["bow_f1"] == 0.7
      # (0.1*100 + 0.3*300 + 0.5*0) / 400
      assert o["cer_w"] == 0.25
      assert o["sec_per_page"] == 2.3
      assert o["table_row_f1"] == nil
      assert o["toc_page_acc"] == nil
      assert o["cer_ro"] == nil
      assert o["order_tau"] == nil
      assert o["cer_dipl"] == nil

      assert Map.keys(s["by_category"]) |> Enum.sort() == ["en", "ru"]
      assert %{"pages" => 2, "cer" => 0.2, "cer_w" => 0.25} = s["by_category"]["en"]
      assert %{"pages" => 1, "cer_w" => +0.0} = s["by_category"]["ru"]
    end

    test "cer_w weights tiny pages less than the plain mean" do
      rs = [res("a", 1.0, stats: %{ref_chars: 2}), res("a", 0.0, stats: %{ref_chars: 998})]
      o = Evals.summarize(rs)["overall"]
      assert o["cer"] == 0.5
      assert o["cer_w"] == 0.002
    end

    test "table, reading-order and diplomatic means ignore pages without them" do
      rs = [
        res("t", 0.1,
          stats: %{table: %{row_f1: 0.8, page_acc: 1.0}, cer_ro: 0.1, order_tau: 1.0}
        ),
        res("t", 0.1,
          stats: %{
            "table" => %{"row_f1" => 0.4, "page_acc" => nil},
            "cer_ro" => 0.3,
            "order_tau" => -1.0
          }
        ),
        res("t", 0.1, stats: %{cer_diplomatic: 0.2}),
        res("t", 0.1, stats: %{error: "boom"})
      ]

      o = Evals.summarize(rs)["overall"]
      assert o["table_row_f1"] == 0.6
      assert o["toc_page_acc"] == 1.0
      assert o["cer_ro"] == 0.2
      assert o["order_tau"] == +0.0
      assert o["cer_dipl"] == 0.2
    end

    test "empty input" do
      assert Evals.summarize([]) == %{"overall" => %{}, "by_category" => %{}}
    end
  end

  describe "eval set data integrity (evals/)" do
    setup do
      %{pages: Evals.pages(), dir: Evals.eval_dir()}
    end

    test "loads every pages*.json", %{pages: pages, dir: dir} do
      expected =
        Path.wildcard(Path.join(dir, "pages*.json"))
        |> Enum.map(&(&1 |> File.read!() |> Jason.decode!() |> length()))
        |> Enum.sum()

      assert length(pages) == expected
      assert expected > 0
    end

    test "ids are unique", %{pages: pages} do
      ids = Enum.map(pages, & &1.id)
      assert ids -- Enum.uniq(ids) == []
    end

    test "every page has required fields, an image source, and a ground-truth .md", %{
      pages: pages
    } do
      for p <- pages do
        for k <- [:id, :category, :image_service, :width, :height, :image] do
          assert Map.get(p, k) not in [nil, ""], "#{p.id} missing #{k}"
        end

        assert is_integer(p.width) and p.width > 0 and is_integer(p.height) and p.height > 0
        # not in git: `mix ocr.evals.fetch_images` puts it here, from image_service
        assert Path.expand(p.image) ==
                 Path.expand(Path.join([Evals.eval_dir(), "images", p.id <> ".jpg"])),
               "#{p.id}: image #{p.image} isn't where fetch_images puts it"

        assert is_binary(p.ground_truth), "#{p.id}: ground truth .md missing"
      end
    end

    test "categories are consistent with the id prefix", %{pages: pages} do
      for p <- pages do
        [prefix, _rest] = String.split(p.id, "__", parts: 2)
        assert String.starts_with?(p.category, prefix), "#{p.id} vs #{p.category}"
        assert Evals.hints(prefix) == Evals.hints(p.category), "#{p.id} vs #{p.category}"
      end
    end

    test "every .table.json parses and has non-empty rows of strings", %{pages: pages, dir: dir} do
      files = Path.wildcard(Path.join([dir, "ground_truth", "*.table.json"]))
      assert files != []

      ids = MapSet.new(pages, & &1.id)

      for f <- files do
        id = f |> Path.basename() |> String.replace_suffix(".table.json", "")
        assert id in ids, "#{f} has no page entry"
        assert %{"tables" => [_ | _] = tables} = Jason.decode!(File.read!(f)), f

        for t <- tables do
          assert [_ | _] = t["rows"], f

          assert Enum.all?(t["rows"], fn r ->
                   is_list(r) and r != [] and Enum.all?(r, &is_binary/1)
                 end),
                 f

          if h = t["header"], do: assert(Enum.all?(h, &is_binary/1), f)
        end
      end

      # loaded pages carry the parsed table truth
      assert Enum.count(pages, & &1.table_truth) == length(files)
    end

    test "table ground truth scores perfectly against its own rows", %{pages: pages} do
      for %{table_truth: %{"tables" => tables} = tt} = p <- pages, tt do
        text =
          tables
          |> Enum.flat_map(fn t -> List.wrap(t["header"] && [t["header"]]) ++ t["rows"] end)
          |> Enum.map_join("\n", fn
            ["entry", e, n] -> "#{e} ...... #{n}"
            ["heading", h] -> h
            cells -> "| " <> Enum.join(cells, " | ") <> " |"
          end)

        s = GlamScribe.Tables.score(text, tt)
        assert s.row_f1 >= 0.95, "#{p.id}: #{inspect(s)}"
      end
    end
  end

  doctest GlamScribe.Evals, only: [order_free?: 1]

  describe "order-free categories" do
    test "a poster page's CER is the order-free one; the ordered one is kept" do
      m = %{cer: 0.77, wer: 0.8}

      assert {%{cer: 0.045, wer: 0.8}, %{cer_ro: 0.045, cer_ordered: 0.77}} =
               GlamScribe.Evals.order_free(m, %{cer_ro: 0.045}, "es_poster")

      # string keys, as stored results have them
      assert {%{cer: 0.045}, %{"cer_ro" => 0.045, "cer_ordered" => 0.77}} =
               GlamScribe.Evals.order_free(m, %{"cer_ro" => 0.045}, "es_poster")
    end

    test "other categories, and pages without an order-free score, keep their CER" do
      m = %{cer: 0.77}
      assert {^m, %{cer_ro: 0.04}} = GlamScribe.Evals.order_free(m, %{cer_ro: 0.04}, "es_print")
      assert {^m, %{}} = GlamScribe.Evals.order_free(m, %{}, "es_poster")
    end
  end
end
