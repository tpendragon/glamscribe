defmodule GlamScribe.PageRouterTest do
  use ExUnit.Case, async: true
  alias GlamScribe.{PageRouter, RoutingPolicy}
  doctest PageRouter, only: [describe_reason: 1, printed_book?: 1]

  test "catalog-language scripts win over the classifier" do
    assert PageRouter.resolve_scripts([:arabic], ["latin"]) == [:arabic]
    assert PageRouter.resolve_scripts(nil, ["cyrillic", "none"]) == [:cyrillic]
    assert PageRouter.resolve_scripts([], ["greek"]) == [:greek]
  end

  describe "blank_check/3" do
    # a sorter's "none" for a blank page, as stored
    defp blank(attrs) do
      %{
        "scripts" => ["latin"],
        "material" => "none",
        "layout" => "image_only",
        "has_text" => false,
        "rotate" => 0
      }
      |> Map.merge(attrs)
      |> PageRouter.decide(nil, :volunteer, "English")
      |> GlamScribe.Evals.json_safe()
      |> Map.put("routed_by", "bea")
    end

    @english %{language: "English", metadata: %{}}
    @print_book %{"material" => "printed", "scripts" => ["latin"]}

    test "a blank page of a print book is read as the book's print" do
      check = PageRouter.blank_check(blank(%{"scripts" => []}), @english, @print_book)
      print = PageRouter.blank_check(blank(%{"material" => "printed"}), @english)

      assert check["pipeline"] == print["pipeline"] and check["reason"] == print["reason"]
      assert check["material"] == "printed" and check["scripts"] == ["latin"]
      assert check["check"] == "blank" and check["has_text"] and check["layout"] == "simple"
      assert check["routed_by"] == "bea"
    end

    test "with nothing from the page or its book, it's unclassified" do
      check = PageRouter.blank_check(blank(%{}), @english)
      assert check["reason"] =~ "Unclassified"
      assert PageRouter.blank_check(blank(%{}), @english, %{}) == check
    end

    test "what the page shows wins over its book" do
      check =
        PageRouter.blank_check(blank(%{"material" => "printed"}), @english, %{
          "material" => "handwritten_modern",
          "scripts" => ["greek"]
        })

      assert check["material"] == "printed" and check["scripts"] == ["latin"]
    end
  end

  describe "decide/3 (the no-model step a coordinator runs)" do
    defp c(attrs) do
      Map.merge(
        %{
          "scripts" => ["latin"],
          "material" => "printed",
          "layout" => "simple",
          "has_text" => true,
          "rotate" => 0
        },
        attrs
      )
    end

    test "no text or image-only pages skip OCR" do
      for profile <- [:accurate, :volunteer] do
        assert %{pipeline: "none", reason: "no text detected"} =
                 PageRouter.decide(c(%{"has_text" => false}), nil, profile)

        assert %{pipeline: "none", reason: "image only"} =
                 PageRouter.decide(c(%{"layout" => "image_only"}), nil, profile)
      end
    end

    test "an unknown rotation counts as upright" do
      assert PageRouter.decide(c(%{"rotate" => 45}), nil, :accurate).rotate == 0
      assert PageRouter.decide(c(%{"rotate" => 90}), nil, :accurate).rotate == 90
    end

    test "a missing reason reads as unspecified" do
      assert PageRouter.describe_reason(nil) == "Unspecified"
    end

    test "names one pipeline (canonical, not runtime-specific) and no stand-in" do
      r = PageRouter.decide(c(%{}), nil, :accurate)
      assert r.pipeline == "chandra-page" and r.scripts == [:latin]
      refute Map.has_key?(r, :browser_ok)

      assert PageRouter.decide(c(%{"material" => "manuscript_premodern"}), [:hebrew], :accurate).pipeline ==
               "genizah-v21b"
    end

    test "a printed book's page the classifier calls a manuscript is read as print" do
      # the verso of a 1928 Earhart book: page stack and binding in shot
      verso =
        c(%{
          "material" => "manuscript_premodern",
          "material_p" => 0.804,
          "material_probs" => %{
            "manuscript_premodern" => 0.804,
            "printed" => 0.075,
            "handwritten_modern" => 0.09,
            "typewritten" => 0.01
          }
        })

      book = %{language: "English", metadata: %{"Format" => ["Book"], "Date" => ["1928"]}}

      r = PageRouter.decide(verso, [:latin], :volunteer, book)
      # routed as a page the classifier called print
      print = PageRouter.decide(c(%{}), [:latin], :volunteer, book)
      assert r.pipeline == print.pipeline and r.reason =~ "English print", inspect(r)
      assert %{material: "printed", material_p: 0.075} = r
      assert %{material_override: "catalog", material_model: "manuscript_premodern"} = r

      ms = PageRouter.decide(verso, [:latin], :volunteer, "English")
      assert ms.material == "manuscript_premodern" and not (ms.reason =~ "print")
      manuscript = ms.reason

      # the catalog doesn't say printed book: the model's call stands
      for md <- [%{"Format" => ["Manuscript"]}, %{"Format" => ["Book", "Manuscripts"]}, %{}, nil] do
        r = PageRouter.decide(verso, [:latin], :volunteer, %{book | metadata: md})
        assert r.reason == manuscript and r.material == "manuscript_premodern", inspect(md)
        refute Map.has_key?(r, :material_override)
      end

      # lithographed books in Arabic script are handwriting
      ar = PageRouter.decide(%{verso | "scripts" => ["arabic"]}, [:arabic], :volunteer, book)
      assert ar.material == "manuscript_premodern"
      refute Map.has_key?(ar, :material_override)

      # without the probabilities (an older worker), nothing to choose from
      bare = Map.delete(verso, "material_probs")
      assert PageRouter.decide(bare, [:latin], :volunteer, book).reason == manuscript

      no_print = %{verso | "material_probs" => %{"manuscript_premodern" => 0.9, "printed" => nil}}
      assert PageRouter.decide(no_print, [:latin], :volunteer, book).reason == manuscript

      # pages called print are untouched
      refute Map.has_key?(
               PageRouter.decide(c(%{}), [:latin], :volunteer, book),
               :material_override
             )
    end

    test "Greek routes carry the catalog's orthography; other routes don't" do
      el = c(%{"scripts" => ["greek"]})
      lang = "Greek, Modern (1453-)"

      mono =
        PageRouter.decide(el, [:greek], :volunteer, %{
          language: lang,
          metadata: %{"Title" => "Φεστιβάλ"}
        })

      assert mono.orthography == "monotonic" and mono.reason =~ "monotonic"

      poly =
        PageRouter.decide(el, [:greek], :volunteer, %{
          language: lang,
          metadata: %{"Date" => "1909"}
        })

      assert poly.orthography == "polytonic" and poly.reason =~ "polytonic"

      # a bare language string still works; unknown orthography routes as polytonic
      assert PageRouter.decide(el, [:greek], :volunteer, lang).reason =~ "polytonic or undated"
      refute Map.has_key?(PageRouter.decide(c(%{}), nil, :volunteer, "English"), :orthography)
    end

    test "a stored route decided again with a language learned later" do
      stored = fn attrs, catalog ->
        c(attrs)
        |> PageRouter.decide(nil, :volunteer, catalog)
        |> GlamScribe.Evals.json_safe()
        |> Map.put("routed_by", "tab")
      end

      # English print with no catalog language: the generic print route
      route = stored.(%{}, nil)
      assert route["reason"] =~ "Print ("

      english = PageRouter.redecide(route, :volunteer, %{language: "English", metadata: %{}})
      assert english["language"] == "English" and english["reason"] =~ "English print"
      # (the test routing table's English print browser read)
      assert english["pipeline"] =~ "browser-" and english["read"]["mode"] == "page"
      assert english["routed_by"] == "tab" and english["material"] == "printed"
      # the same as deciding with that language in the first place
      assert english == stored.(%{}, "English")

      # back to a route without a browser read: the old read goes
      assert english |> PageRouter.redecide(:accurate, nil) |> Map.has_key?("read") == false

      # Greek: the orthography follows the catalog
      greek = stored.(%{"scripts" => ["greek"]}, nil)
      refute Map.has_key?(greek, "orthography")

      mono =
        PageRouter.redecide(greek, :volunteer, %{language: "Greek", metadata: %{"Date" => "1990"}})

      assert mono["orthography"] == "monotonic"
    end

    test ":volunteer picks the browser model only where evals show it's as good" do
      vol = fn attrs, hint, lang -> PageRouter.decide(c(attrs), hint, :volunteer, lang) end
      browser = "browser-lighton3-1b"

      # Chandra 2's reads (approved 2026-11-29): whole page capped at 2.6 MP
      chandra = %{max_side: 2000, max_pixels: 2_600_000, max_new_tokens: 8192, mode: "page"}

      # English print and typescript: Chandra 2
      for attrs <- [%{}, %{"material" => "typewritten"}] do
        en = vol.(attrs, nil, "English")
        assert en.pipeline == "browser-chandra2" and en.read == chandra
      end

      # Spanish print: 1540 px; Spanish tables (approved 2026-11-28): 1540 px
      # with room for 8192 tokens
      es = vol.(%{}, nil, "Spanish")
      assert es.pipeline == browser and es.read == %{max_side: 1540, mode: "page"}

      es = vol.(%{"layout" => "table_or_toc"}, nil, "Spanish")
      assert es.pipeline == browser
      assert es.read == %{max_side: 1540, mode: "page", max_new_tokens: 8192}

      # Russian (also with English in the catalog): 1540 px
      for lang <- ["Russian", "Russian; English"] do
        ru = vol.(%{}, [:cyrillic], lang)
        assert ru.pipeline == browser and ru.read.max_side == 1540
      end

      # Greek print with no date falls in the polytonic cell: Chandra 2
      el = vol.(%{}, [:greek], "Greek, Modern")
      assert el.pipeline == "browser-chandra2" and el.read == chandra

      # Latin manuscripts: Chandra 2
      la = vol.(%{"material" => "manuscript_premodern"}, nil, "Latin")
      assert la.pipeline == "browser-chandra2" and la.read == chandra

      # Japanese woodblock: Chandra 2; other CJK, approved for native Ovis,
      # goes to Chandra 2 too (volunteers read in browsers only)
      ja = vol.(%{"material" => "woodblock"}, [:han, :kana], "Japanese")
      assert ja.pipeline == "browser-chandra2" and ja.read == chandra
      assert vol.(%{}, [:han], "Chinese").pipeline == "browser-chandra2"

      # Hebrew print (also with English): Chandra 2;
      # Hebrew manuscripts and tables stay off the browser
      for hint <- [[:hebrew], [:hebrew, :latin]] do
        he = vol.(%{}, hint, "Hebrew")
        assert he.pipeline == "browser-chandra2"
        assert he.read == chandra
        assert he.rotate == 0
      end

      # the rest was approved for a native model: volunteers get its browser
      # copy (Chandra, LightOn 4B), or browser Chandra 2 when it has none,
      # read the way the table usually reads that model
      for {attrs, hint, lang, want} <- [
            {%{"material" => "manuscript_premodern"}, [:hebrew], "Hebrew", "browser-chandra2"},
            {%{"layout" => "table_or_toc"}, [:hebrew], "Hebrew", "browser-chandra2"},
            {%{}, nil, "French", "browser-chandra2"},
            {%{}, nil, nil, "browser-chandra2"},
            {%{"layout" => "table_or_toc"}, nil, "English", "browser-lighton3-4b"},
            # a handwritten table (a lending-library card) reads as handwriting
            {%{"layout" => "table_or_toc", "material" => "handwritten_modern"}, nil, "English",
             "browser-chandra2"},
            {%{"layout" => "table_or_toc", "material" => "mixed_form"}, nil, "English",
             "browser-chandra2"},
            {%{"material" => "manuscript_premodern"}, nil, "English", "browser-chandra2"},
            {%{"layout" => "table_or_toc"}, [:cyrillic], "Russian", "browser-lighton3-4b"},
            {%{}, [:cyrillic, :greek], nil, "browser-chandra2"}
          ] do
        r = vol.(attrs, hint, lang)
        assert r.pipeline == want, "#{inspect({attrs, hint, lang})} -> #{r.pipeline}"

        assert r.read ==
                 RoutingPolicy.usual_read(want)
                 |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
      end

      # the local accurate profile never picks a browser model
      assert PageRouter.decide(c(%{}), nil, :accurate, "English").pipeline == "chandra-page"
    end

    test "catalog hints win and bogus input is sanitized" do
      r = PageRouter.decide(c(%{"scripts" => ["bogus"], "rotate" => 45}), [:hebrew], :accurate)
      assert r.scripts == [:hebrew]
      assert r.rotate == 0
      assert r.pipeline == "chandra-page"
      assert PageRouter.decide(c(%{"rotate" => 180}), nil, :accurate).rotate == 180
    end
  end

  describe "tables vs tables of contents (PP-DocLayoutV3's table_kind)" do
    defp zh(attrs), do: Map.merge(c(%{"scripts" => ["han"]}), attrs)

    test "Chinese tables: the 4B in a browser for volunteers, Chandra 2 otherwise" do
      t = zh(%{"layout" => "simple", "table_kind" => "table"})
      v = PageRouter.decide(t, [:han], :volunteer, "Chinese")
      assert v.pipeline == "browser-lighton3-4b" and v.read == %{max_side: 1024, mode: "page"}
      assert v.layout == "table_or_toc" and v.table_kind == "table"
      assert PageRouter.decide(t, [:han], :accurate).pipeline == "chandra-page"
    end

    test "Chinese TOCs: Chandra for accuracy, browser Chandra 2 for volunteers (approved 2026-11-29)" do
      toc = zh(%{"layout" => "table_or_toc", "table_kind" => "toc"})

      r = PageRouter.decide(toc, [:han], :accurate, "Chinese")
      assert r.pipeline == "chandra-page"
      refute Map.has_key?(r, :read)

      r = PageRouter.decide(toc, [:han], :volunteer, "Chinese")
      assert r.pipeline == "browser-chandra2" and r.read.max_pixels == 2_600_000
    end

    test "table-or-TOC the layout model couldn't call is treated as a table" do
      unk = zh(%{"layout" => "table_or_toc"})

      assert PageRouter.decide(unk, [:han], :volunteer, "Chinese").pipeline ==
               "browser-lighton3-4b"

      # plain Chinese text (native Ovis for the accurate profile): browser Chandra 2
      assert PageRouter.decide(zh(%{}), [:han], :volunteer, "Chinese").pipeline ==
               "browser-chandra2"

      assert PageRouter.decide(zh(%{}), [:han], :accurate, "Chinese").pipeline == "ovis"

      # Japanese tables fall in the CJK table-of-contents cell, approved for
      # browser Chandra 2 on 2026-11-29
      ja = Map.merge(unk, %{"scripts" => ["han", "kana"]})

      assert PageRouter.decide(ja, [:han, :kana], :volunteer, "Japanese").pipeline ==
               "browser-chandra2"
    end

    test "a table the page classifier missed takes English print to LightOn 4B" do
      en = c(%{"table_kind" => "table"})

      assert PageRouter.decide(c(%{}), nil, :volunteer, "English").pipeline ==
               "browser-chandra2"

      # (approved for native LightOn 4B: its browser copy)
      assert PageRouter.decide(en, nil, :volunteer, "English").pipeline == "browser-lighton3-4b"
      assert PageRouter.decide(en, nil, :accurate, "English").pipeline == "lighton4b"
      # Spanish tables were measured in the browser at 1540 px
      es = PageRouter.decide(en, nil, :volunteer, "Spanish")
      assert es.pipeline == "browser-lighton3-1b" and es.read.max_side == 1540
      # bogus values are ignored
      assert PageRouter.decide(c(%{"table_kind" => "chart"}), nil, :volunteer).table_kind == nil
    end

    test "merge_layout/2 adds the call from a layout result" do
      l = %{
        width: 100,
        height: 100,
        regions: [%{bbox: [0, 0, 90, 60], label: "toc", score: 0.97}]
      }

      assert PageRouter.merge_layout(%{"layout" => "simple"}, l)["table_kind"] == "toc"

      assert PageRouter.merge_layout(%{}, %{width: 100, height: 100, regions: []})["table_kind"] ==
               nil
    end
  end

  describe "merge_script/2 (page classifier + crop script model)" do
    @page %{
      "scripts" => ["latin"],
      "material" => "printed",
      "layout" => "simple",
      "has_text" => true,
      "rotate" => 180
    }

    test "the script model's scripts and rotation win when it found text" do
      s = %{
        "has_text" => true,
        "scripts" => ["hebrew"],
        "rotate" => 0,
        "shares" => %{"hebrew" => 0.9},
        "orientation" => 0,
        "orientation_votes" => 0.95,
        "text_windows" => 30
      }

      m = PageRouter.merge_script(@page, s)
      assert m["scripts"] == ["hebrew"] and m["rotate"] == 0
      assert m["material"] == "printed" and m["layout"] == "simple" and m["has_text"]
      assert m["script_model"]["shares"] == %{"hebrew" => 0.9}

      # and the decision uses them
      assert PageRouter.decide(m, nil, :volunteer).scripts == [:hebrew]
    end

    test "Hebrew pages rotate only on the script model's say-so" do
      he = %{@page | "scripts" => ["hebrew"]}
      # the page classifier's 180 on Hebrew is its known false positive
      assert PageRouter.decide(he, nil, :volunteer).rotate == 0
      assert PageRouter.decide(he, [:hebrew], :volunteer).rotate == 0

      s = %{"has_text" => true, "scripts" => ["hebrew"], "rotate" => 180}
      m = PageRouter.merge_script(he, s)
      assert m["rotate_source"] == "script_model"
      assert PageRouter.decide(m, [:hebrew], :volunteer).rotate == 180
    end

    test "no text from the script model leaves the page classifier's answer" do
      assert PageRouter.merge_script(@page, %{"has_text" => false, "scripts" => ["none"]}) ==
               @page
    end
  end

  test "every routed pipeline exists" do
    for p <-
          ~w(none genizah-v21b genizah-v22a ovis lighton4b qwen35-4b>chandra nemotron nemotron-page),
        do: assert(Map.has_key?(GlamScribe.Models.pipelines(), p), p)

    assert "browser-lighton3-1b" in GlamScribe.Models.browser_pipelines()
  end

  test "region_url applies IIIF rotation after cropping" do
    assert GlamScribe.IIIF.region_url("svc", [0, 0, 100, 50], 1600, 180) ==
             "svc/0,0,100,50/full/180/default.jpg"

    assert GlamScribe.IIIF.region_url("svc", [0, 0, 100, 50]) =~ "/0/default.jpg"
  end
end
