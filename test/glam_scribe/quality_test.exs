defmodule GlamScribe.QualityTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Quality

  @prose "The quick brown fox jumps over the lazy dog while the committee deliberates."

  describe "assess/2 basics" do
    test "clean text with no context is ok" do
      assert %{ok: true, flags: [], stats: %{chars: chars, scripts: %{latin: _}}} =
               Quality.assess(%{text: @prose})

      assert chars == String.length(@prose)
    end

    test "nil text is treated as empty" do
      assert %{stats: %{chars: 0}} = Quality.assess(%{text: nil})
    end
  end

  describe "stuck?/2" do
    test "a read stuck on one token from the first" do
      # a WebGPU adapter's reading of a page of English print
      assert Quality.stuck?("热线", 1024)
      assert Quality.stuck?("!", 1024)
      assert Quality.stuck?(String.duplicate("ab", 50), 2048)
    end

    test "a real reading, a short one, or one with no token count isn't" do
      # 540 tokens for the same page, read correctly
      refute Quality.stuck?(String.duplicate("dinian vessels find ", 130), 540)
      # a dense page that ran on and looped near its end keeps what it read
      refute Quality.stuck?(String.duplicate("x", 3000), 4096)
      # under the loop check's span, a read can't have been cut as a loop
      refute Quality.stuck?("14", 12)
      refute Quality.stuck?("热线", nil)
      refute Quality.stuck?(nil, 1024)
    end
  end

  describe "degenerate?/1" do
    test "a reading with characters but no letter or digit is degenerate" do
      for t <- ["!", "!!!!", " !\n", "...\n...", "* * *", "\u2014"],
          do: assert(Quality.degenerate?(t), inspect(t))
    end

    test "empty readings, real text in any script, and numbers alone are not" do
      for t <- [
            "",
            "  \n",
            nil,
            "14",
            "A",
            "No! No!! No!!!",
            "\u4e09\u5341\u4e8c",
            "\u05e9\u05dc\u05d5\u05dd",
            "Ⅳ"
          ],
          do: refute(Quality.degenerate?(t), inspect(t))
    end
  end

  describe ":truncated" do
    test "flags truncated or aborted results" do
      assert :truncated in Quality.assess(%{text: @prose, truncated: true}).flags
      assert :truncated in Quality.assess(%{text: "", aborted: :repeat_limit}).flags
      refute :truncated in Quality.assess(%{text: @prose, truncated: false}).flags
    end
  end

  describe ":repetition" do
    test "flags a short unit repeated many times" do
      assert :repetition in Quality.assess(%{text: String.duplicate("la la ", 40)}).flags
    end

    test "flags the xxkxxk… runaway" do
      text = "Real text first. " <> String.duplicate("xxk", 60)
      assert %{ok: false, flags: [:repetition]} = Quality.assess(%{text: text})
    end

    test "does not flag normal prose" do
      refute Quality.repetitive?(String.duplicate(@prose <> " ", 1))
      refute Quality.repetitive?(Enum.map_join(1..30, " ", &"word#{&1}"))
    end

    test "short strings are never repetitive" do
      refute Quality.repetitive?(String.duplicate("a", 79))
    end

    test "a run under 120 chars is not enough" do
      # 8 x "abcdefgh" = 64 chars of run inside >= 80 bytes
      text =
        "Some ordinary heading text here. " <> String.duplicate("ab", 8) <> " more prose follows"

      refute Quality.repetitive?(text)
    end

    test "highly compressible long output is repetitive even without a tight loop" do
      unit = Enum.map_join(1..15, " ", &"token#{&1}")
      text = String.duplicate(unit <> "\n", 12)
      assert Quality.compress_ratio(text) < 0.12
      assert Quality.repetitive?(text)
    end
  end

  describe "compress_ratio/1" do
    test "returns 1.0 below 400 bytes" do
      assert Quality.compress_ratio(String.duplicate("a", 399)) == 1.0
    end

    test "is small for repetitive and larger for varied text" do
      assert Quality.compress_ratio(String.duplicate("abcdefgh", 100)) < 0.1
      varied = :crypto.strong_rand_bytes(600) |> Base.encode64()
      assert Quality.compress_ratio(varied) > 0.5
    end
  end

  describe ":empty" do
    test "flags empty output for a sizable text region" do
      assert :empty in Quality.assess(%{text: ""}, %{label: "text", region_area: 0.2}).flags
      assert :empty in Quality.assess(%{text: "a"}, %{region_area: 0.2}).flags
    end

    test "not for tiny regions or non-text labels" do
      refute :empty in Quality.assess(%{text: ""}, %{label: "text", region_area: 0.005}).flags
      refute :empty in Quality.assess(%{text: ""}, %{label: "image", region_area: 0.5}).flags

      refute :empty in Quality.assess(%{text: ""}, %{label: "page_number", region_area: 0.5}).flags
    end
  end

  describe ":sparse" do
    test "flags a big text block with almost no text" do
      assert :sparse in Quality.assess(%{text: "short text"}, %{label: "text", region_area: 0.5}).flags

      assert :sparse in Quality.assess(%{text: "ab"}, %{region_area: 0.2}).flags
    end

    test "threshold is ~12 chars per 1% of page area" do
      area = 0.1
      enough = String.duplicate("x", 120)
      short = String.duplicate("x", 119)
      refute :sparse in Quality.assess(%{text: enough}, %{label: "text", region_area: area}).flags
      assert :sparse in Quality.assess(%{text: short}, %{label: "text", region_area: area}).flags
    end

    test "not for small regions" do
      refute :sparse in Quality.assess(%{text: "ab"}, %{label: "text", region_area: 0.05}).flags
    end

    test "not for CJK pages (expected :han) or vertical text" do
      ctx = %{label: "text", region_area: 0.5}

      refute :sparse in Quality.assess(%{text: "短い"}, Map.put(ctx, :expected_scripts, [:han])).flags

      refute :sparse in Quality.assess(
               %{text: "短い"},
               Map.put(ctx, :expected_scripts, [:han, :kana])
             ).flags

      refute :sparse in Quality.assess(%{text: "短い"}, %{ctx | label: "vertical_text"}).flags
    end

    test "not for titles, headers and other non-body labels" do
      for l <- ~w(title paragraph_title header caption) do
        refute :sparse in Quality.assess(%{text: "Title"}, %{label: l, region_area: 0.3}).flags
      end
    end

    test "empty output is :empty, not :sparse" do
      flags = Quality.assess(%{text: ""}, %{label: "text", region_area: 0.5}).flags
      assert flags == [:empty]
    end
  end

  describe ":wrong_script" do
    test "flags output mostly in an unexpected script" do
      text = "Это русский текст довольно длинный"
      assert :wrong_script in Quality.assess(%{text: text}, %{expected_scripts: [:latin]}).flags

      refute :wrong_script in Quality.assess(%{text: text}, %{expected_scripts: [:cyrillic]}).flags
    end

    test "any of several expected scripts counts" do
      text = "ひらがなとカタカナと漢字が混ざった文章です。ひらがなとカタカナ"

      refute :wrong_script in Quality.assess(%{text: text}, %{expected_scripts: [:han, :kana]}).flags
    end

    test "needs at least 20 letters" do
      refute :wrong_script in Quality.assess(%{text: "Привет мир"}, %{expected_scripts: [:latin]}).flags
    end

    test "nil or [] expected scripts disables the check" do
      text = "Это русский текст довольно длинный"
      refute :wrong_script in Quality.assess(%{text: text}, %{expected_scripts: nil}).flags
      refute :wrong_script in Quality.assess(%{text: text}, %{expected_scripts: []}).flags
    end

    test "digits and punctuation are not letters" do
      text = "12345 67890 !!! ??? ... 2024-01-01 abcdefghijklmnopqrst"
      refute :wrong_script in Quality.assess(%{text: text}, %{expected_scripts: [:latin]}).flags
    end
  end

  describe ":low_confidence" do
    defp conf(lr, n), do: %{low_rate: lr, n: n, mean_logprob: -0.3}

    test "only when a threshold is set and n >= 8" do
      r = %{text: @prose, confidence: conf(0.5, 8)}
      assert :low_confidence in Quality.assess(r, %{confidence_threshold: 0.08}).flags
      refute :low_confidence in Quality.assess(r, %{}).flags
      refute :low_confidence in Quality.assess(r, %{confidence_threshold: nil}).flags

      refute :low_confidence in Quality.assess(
               %{r | confidence: conf(0.5, 7)},
               %{confidence_threshold: 0.08}
             ).flags
    end

    test "rate must exceed the threshold" do
      ctx = %{confidence_threshold: 0.08}

      refute :low_confidence in Quality.assess(%{text: @prose, confidence: conf(0.08, 50)}, ctx).flags

      assert :low_confidence in Quality.assess(%{text: @prose, confidence: conf(0.081, 50)}, ctx).flags
    end

    test "missing confidence is fine" do
      ctx = %{confidence_threshold: 0.08}
      assert Quality.assess(%{text: @prose, confidence: nil}, ctx).ok
      assert Quality.assess(%{text: @prose}, ctx).ok
    end
  end

  test "multiple flags are reported in check order" do
    r = %{text: String.duplicate("xxk", 60), truncated: true}
    assert Quality.assess(r).flags == [:truncated, :repetition]
  end

  describe "script_histogram/1" do
    test "counts letters per script and ignores the rest" do
      assert Quality.script_histogram("abc ÉÈ 123 !") == %{latin: 5}
      assert Quality.script_histogram("Привет") == %{cyrillic: 6}
      assert Quality.script_histogram("مرحبا") == %{arabic: 5}
      assert Quality.script_histogram("שלום") == %{hebrew: 4}
      assert Quality.script_histogram("αβγ") == %{greek: 3}
      assert Quality.script_histogram("中文") == %{han: 2}
      assert Quality.script_histogram("ひらカタ") == %{kana: 4}
      assert Quality.script_histogram("한국") == %{hangul: 2}
      assert Quality.script_histogram("𠀀") == %{han: 1}
      assert Quality.script_histogram("") == %{}
      assert Quality.script_histogram("a中b") == %{latin: 2, han: 1}
    end
  end

  describe "scripts_for_language/1" do
    test "maps language names and codes" do
      cases = %{
        "Russian" => [:cyrillic],
        "ukr" => [:cyrillic],
        "Persian" => [:arabic],
        "Ottoman Turkish" => [:arabic],
        "ar" => [:arabic],
        "Japanese" => [:han, :kana],
        "ja" => [:han, :kana],
        "Chinese" => [:han],
        "zh-Hant" => [:han],
        "Korean" => [:hangul, :han],
        "Yiddish" => [:hebrew],
        "Hebrew" => [:hebrew],
        "Greek, Modern" => [:greek],
        "English" => [:latin],
        "Spanish" => [:latin],
        "Latin" => [:latin],
        "en" => [:latin]
      }

      for {lang, expected} <- cases do
        assert Quality.scripts_for_language(lang) == expected, lang
      end
    end

    test "unknown or nil gives nil" do
      assert Quality.scripts_for_language(nil) == nil
      assert Quality.scripts_for_language("Klingon") == nil
    end
  end
end
