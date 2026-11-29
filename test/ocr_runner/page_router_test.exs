defmodule OcrRunner.PageRouterTest do
  use ExUnit.Case, async: true
  alias OcrRunner.PageRouter
  doctest PageRouter, only: [describe_reason: 1]

  defp a(over),
    do:
      Map.merge(%{scripts: [:latin], material: "printed", layout: "simple", has_text: true}, over)

  test "no text or image-only pages skip OCR" do
    assert {"none", _} = PageRouter.choose(a(%{has_text: false}))
    assert {"none", _} = PageRouter.choose(a(%{layout: "image_only"}))
  end

  test "script-specific routes" do
    assert {"genizah-v21b", _} =
             PageRouter.choose(a(%{scripts: [:hebrew], material: "manuscript_premodern"}))

    assert {"tesseract", _} = PageRouter.choose(a(%{scripts: [:hebrew]}))
    assert {"chandra-page", _} = PageRouter.choose(a(%{scripts: [:hebrew]}), :accurate)
    assert {"ovis", _} = PageRouter.choose(a(%{scripts: [:han, :kana], material: "woodblock"}))

    assert {"lighton4b", _} =
             PageRouter.choose(a(%{scripts: [:arabic], material: "manuscript_premodern"}))

    assert {"qwen35-4b>chandra", _} = PageRouter.choose(a(%{scripts: [:arabic]}))
    # typewritten / modern handwriting Arabic script is not a manuscript
    assert {"qwen35-4b>chandra", _} =
             PageRouter.choose(a(%{scripts: [:arabic], material: "handwritten_modern"}))
  end

  test "Latin-script material and layout routes" do
    assert {"nemotron-page", _} = PageRouter.choose(a(%{}))
    # printed pages go to Nemotron whole-page regardless of the (noisy) layout label
    assert {"nemotron-page", _} = PageRouter.choose(a(%{layout: "complex"}))
    assert {"chandra-page", _} = PageRouter.choose(a(%{}), :accurate)
    assert {"lighton4b", _} = PageRouter.choose(a(%{layout: "table_or_toc"}))

    for m <- ~w(typewritten handwritten_modern mixed_form manuscript_premodern),
        do: assert({"lighton4b", _} = PageRouter.choose(a(%{material: m})))

    assert {"lighton4b", "fallback"} = PageRouter.choose(a(%{material: "none"}))
  end

  test "catalog-language scripts win over the classifier" do
    assert PageRouter.resolve_scripts([:arabic], ["latin"]) == [:arabic]
    assert PageRouter.resolve_scripts(nil, ["cyrillic", "none"]) == [:cyrillic]
    assert PageRouter.resolve_scripts([], ["greek"]) == [:greek]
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

    test "no text skips OCR on the accurate/volunteer profiles too" do
      assert %{pipeline: "none"} = PageRouter.decide(c(%{"has_text" => false}), nil, :accurate)
    end

    test "an unknown rotation counts as upright" do
      assert PageRouter.decide(c(%{"rotate" => 45}), nil).rotate == 0
      assert PageRouter.decide(c(%{"rotate" => 90}), nil).rotate == 90
    end

    test "a missing reason reads as unspecified" do
      assert PageRouter.describe_reason(nil) == "Unspecified"
    end

    test "names one pipeline (canonical, not runtime-specific) and no stand-in" do
      r = PageRouter.decide(c(%{}), nil, :accurate)
      assert r.pipeline == "chandra-page" and r.scripts == [:latin]
      refute Map.has_key?(r, :browser_ok)

      assert PageRouter.decide(c(%{"material" => "manuscript_premodern"}), [:hebrew]).pipeline ==
               "genizah-v21b"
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

    test ":volunteer picks the browser model only where evals show it's as good" do
      vol = fn attrs, hint, lang -> PageRouter.decide(c(attrs), hint, :volunteer, lang) end
      browser = "browser-lighton3-1b"

      # English print: whole page at 1024 px
      en = vol.(%{}, nil, "English")
      assert en.pipeline == browser
      assert en.read == %{max_side: 1024, mode: "page"}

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

      # Greek print: region by region, crops up to 1540 px, whole page at 1024
      el = vol.(%{}, [:greek], "Greek, Modern")
      assert el.pipeline == browser
      assert el.read == %{max_side: 1540, mode: "regions", page_max_side: 1024}

      # Latin manuscripts: 1540 px
      la = vol.(%{"material" => "manuscript_premodern"}, nil, "Latin")
      assert la.pipeline == browser and la.read.max_side == 1540

      # Japanese woodblock: the 4B (opt-in, big machines); other CJK stays on Ovis
      ja = vol.(%{"material" => "woodblock"}, [:han, :kana], "Japanese")
      assert ja.pipeline == "browser-lighton3-4b"
      assert ja.read == %{max_side: 1024, mode: "page"}
      assert vol.(%{}, [:han], "Chinese").pipeline == "ovis"

      # Hebrew print (also with English): Chandra 2, whole page capped at 1.2 MP;
      # Hebrew manuscripts and tables stay off the browser
      for hint <- [[:hebrew], [:hebrew, :latin]] do
        he = vol.(%{}, hint, "Hebrew")
        assert he.pipeline == "browser-chandra2"
        assert he.read == %{max_side: 1540, max_pixels: 1_200_000, mode: "page"}
        assert he.rotate == 0
      end

      assert vol.(%{"material" => "manuscript_premodern"}, [:hebrew], "Hebrew").pipeline ==
               "genizah-v21b"

      assert vol.(%{"layout" => "table_or_toc"}, [:hebrew], "Hebrew").pipeline == "chandra-page"

      # the rest stays on the accurate pick, with no browser read options
      for {attrs, hint, lang, want} <- [
            {%{}, nil, "French", "chandra-page"},
            {%{}, nil, nil, "chandra-page"},
            {%{"layout" => "table_or_toc"}, nil, "English", "lighton4b"},
            {%{"material" => "typewritten"}, nil, "English", "lighton4b"},
            {%{"material" => "manuscript_premodern"}, nil, "English", "chandra-page"},
            {%{"layout" => "table_or_toc"}, [:cyrillic], "Russian", "lighton4b"},
            {%{}, [:cyrillic, :greek], nil, "chandra-page"}
          ] do
        r = vol.(attrs, hint, lang)
        assert r.pipeline == want, "#{inspect({attrs, hint, lang})} -> #{r.pipeline}"
        refute Map.has_key?(r, :read)
      end

      # the local accurate profile never picks a browser model
      assert PageRouter.decide(c(%{}), nil, :accurate, "English").pipeline == "chandra-page"
    end

    test "catalog hints win and bogus input is sanitized" do
      r = PageRouter.decide(c(%{"scripts" => ["bogus"], "rotate" => 45}), [:hebrew])
      assert r.scripts == [:hebrew]
      assert r.rotate == 0
      assert r.pipeline == "tesseract"
      assert PageRouter.decide(c(%{"rotate" => 180}), nil).rotate == 180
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
      assert PageRouter.decide(t, [:han], :fast).pipeline == "chandra-page"
    end

    test "Chinese TOCs: Chandra for accuracy, the browser 4B for volunteers (approved 2026-11-28)" do
      toc = zh(%{"layout" => "table_or_toc", "table_kind" => "toc"})

      # approvals set accurate and volunteer; :fast keeps the hand-made choice
      for {profile, pipeline} <- [accurate: "chandra-page", fast: "ovis"] do
        r = PageRouter.decide(toc, [:han], profile, "Chinese")
        assert r.pipeline == pipeline, "#{profile} -> #{r.pipeline}"
        refute Map.has_key?(r, :read)
      end

      r = PageRouter.decide(toc, [:han], :volunteer, "Chinese")
      assert r.pipeline == "browser-lighton3-4b" and r.read == %{max_side: 1024, mode: "page"}
    end

    test "table-or-TOC the layout model couldn't call is treated as a table" do
      unk = zh(%{"layout" => "table_or_toc"})

      assert PageRouter.decide(unk, [:han], :volunteer, "Chinese").pipeline ==
               "browser-lighton3-4b"

      # plain Chinese text and Japanese tables keep Ovis
      assert PageRouter.decide(zh(%{}), [:han], :volunteer, "Chinese").pipeline == "ovis"

      # Japanese tables fall in the CJK table-of-contents cell, approved for the
      # browser 4B on 2026-11-28
      ja = Map.merge(unk, %{"scripts" => ["han", "kana"]})

      assert PageRouter.decide(ja, [:han, :kana], :volunteer, "Japanese").pipeline ==
               "browser-lighton3-4b"
    end

    test "a table the page classifier missed takes English print off the 1024 px browser read" do
      en = c(%{"table_kind" => "table"})

      assert PageRouter.decide(c(%{}), nil, :volunteer, "English").pipeline ==
               "browser-lighton3-1b"

      assert PageRouter.decide(en, nil, :volunteer, "English").pipeline == "lighton4b"
      # Spanish tables were measured in the browser at 1540 px
      es = PageRouter.decide(en, nil, :volunteer, "Spanish")
      assert es.pipeline == "browser-lighton3-1b" and es.read.max_side == 1540
      # bogus values are ignored
      assert PageRouter.decide(c(%{"table_kind" => "chart"}), nil).table_kind == nil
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
      assert PageRouter.decide(m, nil).scripts == [:hebrew]
    end

    test "Hebrew pages rotate only on the script model's say-so" do
      he = %{@page | "scripts" => ["hebrew"]}
      # the page classifier's 180 on Hebrew is its known false positive
      assert PageRouter.decide(he, nil).rotate == 0
      assert PageRouter.decide(he, [:hebrew]).rotate == 0

      s = %{"has_text" => true, "scripts" => ["hebrew"], "rotate" => 180}
      m = PageRouter.merge_script(he, s)
      assert m["rotate_source"] == "script_model"
      assert PageRouter.decide(m, [:hebrew]).rotate == 180
    end

    test "no text from the script model leaves the page classifier's answer" do
      assert PageRouter.merge_script(@page, %{"has_text" => false, "scripts" => ["none"]}) ==
               @page
    end
  end

  test "every routed pipeline exists" do
    for p <-
          ~w(none genizah-v21b genizah-v22a ovis lighton4b qwen35-4b>chandra nemotron nemotron-page),
        do: assert(Map.has_key?(OcrRunner.Models.pipelines(), p), p)

    assert "browser-lighton3-1b" in OcrRunner.Models.browser_pipelines()
  end

  test "region_url applies IIIF rotation after cropping" do
    assert OcrRunner.IIIF.region_url("svc", [0, 0, 100, 50], 1600, 180) ==
             "svc/0,0,100,50/full/180/default.jpg"

    assert OcrRunner.IIIF.region_url("svc", [0, 0, 100, 50]) =~ "/0/default.jpg"
  end
end
