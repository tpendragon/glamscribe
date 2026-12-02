defmodule GlamScribe.MetricsTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Metrics

  describe "normalize/1" do
    test "strips markdown headings, bold, code and list bullets" do
      assert Metrics.normalize("# Title\n## Sub") == "Title Sub"
      assert Metrics.normalize("**bold** and __strong__ and `code`") == "bold and strong and code"
      assert Metrics.normalize("- item one\n* item two\n  - nested") == "item one item two nested"
    end

    test "strips HTML tags" do
      assert Metrics.normalize("<p>Hello <b>world</b></p><br/>end") == "Hello world end"
    end

    test "unifies curly quotes and dashes" do
      assert Metrics.normalize("“a” „b“ «c» ‘d’ ‚e") == ~s("a" "b" "c" 'd' 'e)
      assert Metrics.normalize("1850–1860 — dash") == "1850-1860 - dash"
    end

    test "removes [?] uncertainty markers" do
      assert Metrics.normalize("the w[?]ord [?] here") == "the word here"
    end

    test "drops table pipes and markdown separator rows" do
      assert Metrics.normalize("| a | b |\n|---|:---:|\n| c | d |") == "a b c d"
      assert Metrics.normalize("a | b\n--- | ---\nc | d") == "a b c d"
    end

    test "dot leaders become a single space" do
      assert Metrics.normalize("Chapter one ........ 5") == "Chapter one 5"
      assert Metrics.normalize("Intro……… 7") == "Intro 7"
      assert Metrics.normalize("Name ____ here") == "Name here"
      # two dots are punctuation, not a leader
      assert Metrics.normalize("etc.. ok") == "etc.. ok"
    end

    test "collapses digit-group spaces in numbers but not across words" do
      assert Metrics.normalize("88 247.2") == "88247.2"
      assert Metrics.normalize("1 234 567") == "1234567"
      assert Metrics.normalize("12 345") == "12345"
      assert Metrics.normalize("12 345") == "12345"
      assert Metrics.normalize("1865 the") == "1865 the"
      # a 4-digit group is not a thousands group
      assert Metrics.normalize("in 1865 1866") == "in 1865 1866"
      assert Metrics.normalize("page 12 3456") == "page 12 3456"
    end

    test "collapses whitespace and trims; NFC-normalizes" do
      assert Metrics.normalize("  a \n\n\t b  ") == "a b"
      assert Metrics.normalize("é") == "é"
    end

    test "is idempotent on a varied sample" do
      for s <- ["# H\n**x** | y\n|---|\n“q” 88 247", "plain text", "表 ...... (49)"] do
        n = Metrics.normalize(s)
        assert Metrics.normalize(n) == n
      end
    end
  end

  describe "score/2" do
    test "identical text scores perfectly" do
      m = Metrics.score("The cat sat.", "The cat sat.")
      assert %{cer: +0.0, wer: +0.0, bow_f1: 1.0, ref_chars: 12, hyp_chars: 12} = m
    end

    test "one substituted word" do
      m = Metrics.score("the dog sat", "the cat sat")
      assert m.cer == Float.round(3 / 11, 4)
      assert m.wer == Float.round(1 / 3, 4)
      assert m.bow_f1 == 0.6667
    end

    test "formatting differences don't count as errors" do
      assert Metrics.score("**“Hello”** — world", ~s("Hello" - world)).cer == 0.0
    end

    test "empty reference: 0.0 for empty hypothesis, 1.0 for any output" do
      assert Metrics.score("", "").cer == 0.0
      assert Metrics.score(nil, nil).cer == 0.0
      assert Metrics.score("  \n ", "").cer == 0.0
      assert Metrics.score("hallucination", "").cer == 1.0
      assert Metrics.score("a much longer hallucinated paragraph", "").cer == 1.0
    end

    test "empty hypothesis against text is a full miss" do
      assert %{cer: 1.0, wer: 1.0, bow_f1: +0.0} = Metrics.score("", "abc def")
      assert Metrics.score(nil, "abc").cer == 1.0
    end

    test "CER can exceed 1.0 for long garbage output" do
      assert Metrics.score("abcdefghij", "x").cer > 1.0
    end

    test "bow_f1 is order-insensitive while cer/wer are not" do
      m = Metrics.score("sat cat the", "the cat sat")
      assert m.bow_f1 == 1.0
      assert m.wer > 0
      assert m.cer > 0
    end

    test "bow_f1 ignores punctuation" do
      assert Metrics.score("Hello, world!", "Hello world").bow_f1 == 1.0
    end

    test "CJK scoring is whitespace-insensitive and counts characters as words" do
      m = Metrics.score("一 二三\n四", "一二\n三四")
      assert %{cer: +0.0, wer: +0.0, bow_f1: 1.0, ref_chars: 4, hyp_chars: 4} = m

      m = Metrics.score("一二X四", "一二三四")
      assert m.cer == 0.25
      assert m.wer == 0.25
    end

    test "Latin scoring keeps spaces as characters" do
      assert Metrics.score("ab", "a b").cer > 0
    end
  end

  describe "levenshtein/2" do
    test "small known cases" do
      lv = fn a, b -> Metrics.levenshtein(String.graphemes(a), String.graphemes(b)) end
      assert lv.("", "") == 0
      assert lv.("abc", "") == 3
      assert lv.("", "abc") == 3
      assert lv.("kitten", "sitting") == 3
      assert lv.("flaw", "lawn") == 2
      assert lv.("abc", "abc") == 0
      assert lv.("ab", "ba") == 2
      assert lv.("中文字", "中字") == 1
    end

    test "works on word lists" do
      assert Metrics.levenshtein(~w(the cat sat), ~w(the dog sat on)) == 2
    end

    test "matches a naive reference implementation on random inputs" do
      :rand.seed(:exsss, {1, 2, 3})

      for _ <- 1..400 do
        a = random_list()
        b = random_list()
        d = Metrics.levenshtein(a, b)
        assert d == naive(a, b), "#{inspect(a)} vs #{inspect(b)}"
        assert d == Metrics.levenshtein(b, a)
        assert d <= max(length(a), length(b))
        assert d >= abs(length(a) - length(b))
      end
    end

    defp random_list do
      n = :rand.uniform(13) - 1
      for _ <- 1..n//1, do: Enum.random(~w(a b c))
    end

    # textbook full-matrix recursion with memo via map
    defp naive(a, b) do
      at = List.to_tuple(a)
      bt = List.to_tuple(b)

      {d, _} = naive_go(tuple_size(at), tuple_size(bt), at, bt, %{})
      d
    end

    defp naive_go(0, j, _, _, memo), do: {j, memo}
    defp naive_go(i, 0, _, _, memo), do: {i, memo}

    defp naive_go(i, j, at, bt, memo) do
      case memo do
        %{{^i, ^j} => v} ->
          {v, memo}

        _ ->
          {x, memo} = naive_go(i - 1, j, at, bt, memo)
          {y, memo} = naive_go(i, j - 1, at, bt, memo)
          {z, memo} = naive_go(i - 1, j - 1, at, bt, memo)
          cost = if elem(at, i - 1) == elem(bt, j - 1), do: 0, else: 1
          v = Enum.min([x + 1, y + 1, z + cost])
          {v, Map.put(memo, {i, j}, v)}
      end
    end
  end

  describe "score_reordered/2" do
    @a "Alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu."
    @b "Omicron pi rho sigma tau upsilon phi chi psi omega and some more words."
    @c "Third block of text which is long enough to anchor properly in place."

    test "same order: cer_ro 0 and tau 1" do
      ref = Enum.join([@a, @b, @c], "\n\n")
      assert Metrics.score_reordered(ref, ref) == %{cer_ro: 0.0, order_tau: 1.0}
    end

    test "a block found nowhere in the reference stays after the block before it" do
      ref = Enum.join([@a, @b], "\n\n")
      hyp = Enum.join([@a, "Zzzzzzzzzzzzzzzzzzzzzz qqqqqqqqqqqqqqq", @b], "\n\n")
      assert %{order_tau: 1.0, cer_ro: cer_ro} = Metrics.score_reordered(hyp, ref)
      assert cer_ro > 0
    end

    test "swapped blocks: cer_ro 0 while plain cer is high" do
      ref = Enum.join([@a, @b], "\n\n")
      hyp = Enum.join([@b, @a], "\n\n")
      assert %{cer_ro: +0.0, order_tau: -1.0} = Metrics.score_reordered(hyp, ref)
      assert Metrics.score(hyp, ref).cer > 0.5
    end

    test "fully reversed order gives tau -1" do
      ref = Enum.join([@a, @b, @c], "\n\n")
      hyp = Enum.join([@c, @b, @a], "\n\n")
      assert Metrics.score_reordered(hyp, ref) == %{cer_ro: 0.0, order_tau: -1.0}
    end

    test "partial reorder gives a tau strictly between -1 and 1" do
      ref = Enum.join([@a, @b, @c], "\n\n")
      hyp = Enum.join([@b, @a, @c], "\n\n")
      %{cer_ro: cer_ro, order_tau: tau} = Metrics.score_reordered(hyp, ref)
      assert cer_ro == 0.0
      assert tau == Float.round(1 / 3, 3)
    end

    test "single block and nil inputs" do
      assert Metrics.score_reordered(@a, @a) == %{cer_ro: 0.0, order_tau: 1.0}
      assert Metrics.score_reordered(nil, nil) == %{cer_ro: 0.0, order_tau: 1.0}
      assert Metrics.score_reordered("", @a).cer_ro == 1.0
    end

    test "recognition errors still show up in cer_ro" do
      hyp = String.replace(@a, "gamma", "gxmmx")
      assert Metrics.score_reordered(hyp, @a).cer_ro > 0
    end

    test "CJK blocks are joined without spaces" do
      ref = "一二三四五六七八九十甲乙丙丁\n\n子丑寅卯辰巳午未申酉戌亥天地"
      hyp = "子丑寅卯辰巳午未申酉戌亥天地\n\n一二三四五六七八九十甲乙丙丁"
      assert Metrics.score_reordered(hyp, ref) == %{cer_ro: 0.0, order_tau: -1.0}
    end
  end

  describe "cjk?/1" do
    test "detects predominantly CJK text" do
      assert Metrics.cjk?("中文文本")
      assert Metrics.cjk?("ひらがなとカタカナ")
      assert Metrics.cjk?("한국어 텍스트")
      assert Metrics.cjk?("目次目録 (49) ab")
    end

    test "rejects Latin, mixed-minority and empty text" do
      refute Metrics.cjk?("English text")
      refute Metrics.cjk?("Mostly English with 中")
      refute Metrics.cjk?("")
      refute Metrics.cjk?("12345 !!!")
    end
  end

  test "a CJK ditto mark scores the same as the straight quote models write" do
    assert Metrics.score("\" | \" | 2 | 长期卷", "〃 | 〃 | 2 | 长期卷").cer == 0.0
  end
end
