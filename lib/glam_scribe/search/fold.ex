defmodule GlamScribe.Search.Fold do
  @moduledoc """
  Text folded for search: the stored text and the query go through the same
  function, so whatever a reader types matches the ways a word is written.

    * case (NFKC first: fullwidth letters, ligatures, `ſ` → `s`)
    * accents and other marks: Latin, Greek (polytonic too), the Cyrillic
      titlo, Hebrew points, Arabic vowel signs and hamza (`أ`, `إ`, `آ` →
      `ا`); not marks that make another letter: kana voicing (`が` stays
      `が`), Indic vowel signs, `й`
    * letter forms: `ς` → `σ`, `ß` → `ss`, `æ`/`œ` → `ae`/`oe`, `ٱ` → `ا`,
      `ى` → `ي`, Arabic tatweel dropped
    * pre-reform Russian: `ѣ` → `е`, `і` → `и`, `ѳ` → `ф`, `ѵ` → `и`, and a
      word-final `ъ` dropped (`хлѣбъ` finds `хлеб`)
    * early-modern Latin script: `v` → `u`, `j` → `i`
    * Chinese characters: traditional and Japanese old forms (kyūjitai) and
      new forms (shinjitai) fold to simplified (`學`, `学` → `学`; `廣`, `広`
      → `广`), from OpenCC's tables (`priv/search/opencc`)
    * layout: zero-width characters and soft hyphens dropped; a line-end
      hyphen before a lowercase letter joins the word (`Mos-\\ncow` → `moscow`);
      punctuation becomes a space; runs of spaces become one

  `fold_with_map/1` also says where each folded piece came from, so a match
  in the folded text can be shown in the original.

      iex> GlamScribe.Search.Fold.fold("Ἡ Καθημερινή, 1925")
      "η καθημερινη 1925"

      iex> GlamScribe.Search.Fold.fold("Mos-\\ncow ﬁne IVLIVS")
      "moscow fine iulius"

      iex> GlamScribe.Search.Fold.fold("хлѣбъ Ёлка й")
      "хлеб елка й"

      iex> GlamScribe.Search.Fold.fold("學校 広島 がっこう")
      "学校 广岛 がっこう"
  """

  @opencc Path.join([:code.priv_dir(:glam_scribe), "search", "opencc"])
  @external_resource Path.join(@opencc, "TSCharacters.txt")
  @external_resource Path.join(@opencc, "JPShinjitaiCharacters.txt")

  # the first value of each "key<TAB>value value" line
  read_table = fn file ->
    for line <- File.stream!(Path.join(@opencc, file)),
        not String.starts_with?(line, "#"),
        [key, values] <- [String.split(String.trim_trailing(line, "\n"), "\t", parts: 2)],
        [value | _] <- [String.split(values, " ", trim: true)],
        key != value,
        into: %{},
        do: {key, value}
  end

  ts = read_table.("TSCharacters.txt")
  # shinjitai → traditional → simplified; then every traditional → simplified
  jp =
    for {k, v} <- read_table.("JPShinjitaiCharacters.txt"), into: %{}, do: {k, Map.get(ts, v, v)}

  @han Map.merge(ts, jp, fn _k, ts_value, _jp -> ts_value end)

  @chars %{
    "ς" => "σ",
    "ß" => "ss",
    "æ" => "ae",
    "œ" => "oe",
    "ٱ" => "ا",
    "ى" => "ي",
    "ѣ" => "е",
    "і" => "и",
    "ѳ" => "ф",
    "ѵ" => "и",
    "v" => "u",
    "j" => "i",
    # dropped
    "ـ" => "",
    "­" => "",
    "​" => "",
    "‌" => "",
    "‍" => "",
    "⁠" => "",
    "﻿" => ""
  }

  @doc "`text` folded."
  def fold(text) when is_binary(text), do: text |> fold_with_map() |> elem(0)

  @doc """
  `{folded, map}`: the folded text, and a map from its byte offsets to the
  original's (`original_range/3`).
  """
  def fold_with_map(text) when is_binary(text) do
    {iodata, entries, size, _space?} = walk(String.graphemes(text), 0, [], [], 0, false)
    # the end: where a match's last piece stops
    entries = [{size, byte_size(text), 0} | entries]
    {IO.iodata_to_binary(iodata), entries |> Enum.reverse() |> List.to_tuple()}
  end

  @doc """
  The original's byte range `{start, length}` for the folded bytes
  `start..start+length`, from `fold_with_map/1`'s map. It runs up to the
  next character kept, so characters folded away at its end (a word-final
  `ъ`) are part of it.
  """
  def original_range(map, start, length) do
    first = index_at(map, start)
    last = index_at(map, start + max(length, 1) - 1)
    {_f, o_start, _} = elem(map, first)
    {_f, o_end, _} = elem(map, last + 1)
    {o_start, o_end - o_start}
  end

  # the index of the entry whose folded piece covers byte `pos` (binary
  # search; the last entry is the end sentinel)
  defp index_at(map, pos), do: index_at(map, pos, 0, tuple_size(map) - 2)

  defp index_at(_map, _pos, lo, hi) when lo >= hi, do: max(lo, 0)

  defp index_at(map, pos, lo, hi) do
    mid = div(lo + hi + 1, 2)
    {f, _, _} = elem(map, mid)
    if f <= pos, do: index_at(map, pos, mid, hi), else: index_at(map, pos, lo, mid - 1)
  end

  # walk(graphemes, original offset, out, map entries, out size, last out was a space?)
  defp walk([], _o, out, entries, size, space?), do: {out, entries, size, space?}

  # a line-end hyphen before a lowercase letter: the word goes on
  defp walk([h, nl, next | rest], o, out, entries, size, space?)
       when h in ["-", "¬"] and nl in ["\n", "\r\n"] do
    if lowercase?(next),
      do: walk([next | rest], o + byte_size(h) + byte_size(nl), out, entries, size, space?),
      else: emit(h, [nl, next | rest], o, out, entries, size, space?)
  end

  defp walk([g | rest], o, out, entries, size, space?),
    do: emit(g, rest, o, out, entries, size, space?)

  defp emit(g, rest, o, out, entries, size, space?) do
    piece =
      case fold_grapheme(g) do
        # pre-reform Russian: a word-final hard sign is spelling, not a letter
        "ъ" -> if word_end?(rest), do: "", else: "ъ"
        p -> p
      end

    next_o = o + byte_size(g)

    cond do
      piece == "" ->
        walk(rest, next_o, out, entries, size, space?)

      piece == " " and space? ->
        walk(rest, next_o, out, entries, size, true)

      true ->
        walk(
          rest,
          next_o,
          [out | piece],
          [{size, o, byte_size(g)} | entries],
          size + byte_size(piece),
          piece == " "
        )
    end
  end

  defp word_end?([]), do: true
  defp word_end?([next | _]), do: not word_char?(next)

  defp lowercase?(g), do: String.downcase(g) == g and String.upcase(g) != g

  # ASCII: the common case, without normalizing
  defp fold_grapheme(<<c>>) when c in ?A..?Z, do: fold_grapheme(<<c + 32>>)
  defp fold_grapheme("v"), do: "u"
  defp fold_grapheme("j"), do: "i"
  defp fold_grapheme(<<c>> = g) when c in ?a..?z or c in ?0..?9, do: g

  defp fold_grapheme(<<c>>) when c < 128,
    do: if(c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v] or punctuation?(<<c>>), do: " ", else: <<c>>)

  defp fold_grapheme(g) do
    folded =
      g
      |> :unicode.characters_to_nfkc_binary()
      |> String.downcase()
      |> :unicode.characters_to_nfd_binary()
      |> strip_marks()
      |> :unicode.characters_to_nfc_binary()
      |> map_chars()

    cond do
      folded == "" -> ""
      String.trim(folded) == "" -> " "
      Regex.match?(~r/^[\p{P}\s]+$/u, folded) -> " "
      true -> folded
    end
  end

  defp punctuation?(g), do: Regex.match?(~r/^\p{P}$/u, g)

  defp map_chars(s) do
    for <<c::utf8 <- s>>, into: "" do
      ch = <<c::utf8>>
      Map.get(@chars, ch) || Map.get(@han, ch, ch)
    end
  end

  # marks that are accents, not parts of a letter; `й` (и + breve) kept
  defp strip_marks(s), do: strip_marks(s, nil, [])

  defp strip_marks(<<>>, _prev, acc), do: acc |> Enum.reverse() |> List.to_string()

  defp strip_marks(<<0x0306::utf8, rest::binary>>, prev, acc) when prev in [0x0438, 0x0418],
    do: strip_marks(rest, 0x0306, [0x0306 | acc])

  defp strip_marks(<<c::utf8, rest::binary>>, _prev, acc) do
    if accent?(c), do: strip_marks(rest, c, acc), else: strip_marks(rest, c, [c | acc])
  end

  defp accent?(c),
    do:
      c in 0x0300..0x036F or c in 0x1AB0..0x1AFF or c in 0x1DC0..0x1DFF or
        c in 0x20D0..0x20FF or c in 0xFE20..0xFE2F or c in 0x0483..0x0489 or
        c in 0x0591..0x05C7 or c in 0x064B..0x065F or c == 0x0670 or c in 0x06D6..0x06ED

  @doc "Whether `g` (a grapheme or more) starts with a letter, digit or mark."
  def word_char?(g), do: Regex.match?(~r/^[\p{L}\p{N}\p{M}]/u, g)

  @doc "Whether `g` starts with a character of a script written without spaces."
  def spaceless?(g),
    do:
      Regex.match?(~r/^[\p{Han}\p{Hiragana}\p{Katakana}\p{Thai}\p{Lao}\p{Khmer}\p{Myanmar}]/u, g)

  @doc "Whether `g` starts with Arabic or Hebrew, whose particles attach to the next word."
  def prefixing?(g), do: Regex.match?(~r/^[\p{Arabic}\p{Hebrew}]/u, g)
end
