defmodule GlamScribe.Search.FoldTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Search.Fold

  doctest Fold

  test "case, accents and letter forms" do
    assert Fold.fold("Δεύτερη παράγραφος.") == "δευτερη παραγραφοσ "
    assert Fold.fold("ὁδὸς ᾠδή ΟΔΟΣ") == "οδοσ ωδη οδοσ"
    assert Fold.fold("Ａ ｆｕｌｌ ſtraße Æsop œuvre") == "a full strasse aesop oeuure"
    assert Fold.fold("café naïve") == "cafe naiue"
  end

  test "Cyrillic: titlo and accents go, й stays, pre-reform letters fold" do
    assert Fold.fold("Ёлка йод") == "елка йод"
    assert Fold.fold("мѣсто Россія ѳеатръ ѵпостась") == "место россия феатр ипостась"
    # a hard sign inside a word is a letter
    assert Fold.fold("объявленіе") == "объявление"
    assert Fold.fold("бг҃ъ") == "бг"
  end

  test "Arabic and Hebrew marks; Arabic letter forms" do
    assert Fold.fold("الْكِتَابُ أحمد إسلام آمن ٱلله على كتـــاب") ==
             "الكتاب احمد اسلام امن الله علي كتاب"

    assert Fold.fold("בְּרֵאשִׁית") == "בראשית"
  end

  test "Japanese and Chinese variants fold together; kana voicing stays" do
    assert Fold.fold("國學") == Fold.fold("国学")
    assert Fold.fold("広") == Fold.fold("廣")
    assert Fold.fold("廣") == "广"
    assert Fold.fold("がか") == "がか"
    assert Fold.fold("体") == Fold.fold("體")
  end

  test "Indic vowel signs are kept" do
    assert Fold.fold("किताब") == "किताब"
  end

  test "layout: hyphenation, punctuation, spaces, invisible characters" do
    assert Fold.fold("Mos-\ncow and Mos-\r\ncow; well-known, Mos-\nCow") ==
             "moscow and moscow well known mos cow"

    assert Fold.fold("a­b c​d  \n\t e") == "ab cd e"
    assert Fold.fold("“quoted” — (yes)!") == " quoted yes "
    assert Fold.fold("") == ""
  end

  test "the map leads every match back to its original text" do
    for text <- [
          "Ἡ Καθημερινή, 1925 — Δεύτερη παράγραφος.",
          "Mos-\ncow ﬁne straße",
          "學校の広島 هذا الكتاب",
          "  spaces   around  "
        ] do
      {folded, map} = Fold.fold_with_map(text)

      for word <- String.split(folded, " ", trim: true) do
        {pos, len} = :binary.match(folded, word)
        {start, olen} = Fold.original_range(map, pos, len)
        original = binary_part(text, start, olen)
        assert String.valid?(original)

        assert Fold.fold(original) |> String.trim() == word,
               "#{inspect(word)} from #{inspect(original)}"
      end
    end
  end

  test "script predicates" do
    assert Fold.spaceless?("東京")
    assert Fold.spaceless?("かな")
    refute Fold.spaceless?("tokyo")
    assert Fold.prefixing?("الكتاب")
    assert Fold.prefixing?("שלום")
    refute Fold.prefixing?("abc")
    assert Fold.word_char?("é")
    refute Fold.word_char?(" ")
  end
end
