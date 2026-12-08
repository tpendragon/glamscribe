defmodule GlamScribe.Export.Layout do
  @moduledoc """
  The geometry shared by the OCR exports (`GlamScribe.Export.Alto`,
  `GlamScribe.Export.Hocr`): a `glam_scribe.page/2` record
  (`GlamScribe.Dataset`) as a page size and blocks of lines of words, each
  with a box, in reading order. The exports only render it (hOCR only the
  measured part: the page and block boxes, and the lines' text).

  Boxes are `{x, y, w, h}` in the page's full-resolution image pixels, the
  same space as the IIIF canvas. Region boxes are the record's
  `[x, y, w, h]` (stored regions are corner boxes in full-size pixels,
  converted and clamped by `GlamScribe.Dataset.regions/1`), so they need no
  scaling.

  The blocks are `GlamScribe.IIIF.Annotations.segments/1`, the same pieces
  as the IIIF annotations and search: one per region with text, in reading
  order, or, for a page read whole, one covering the page. Blocks whose
  text has no words are left out.

  Models give a box per region, not per line or word, so **line and word
  positions are estimated**: a block's height is split evenly between its
  lines, and a line's width between its words in proportion to their length
  in characters (from the right edge for right-to-left lines, `rtl?/1`).
  They are good enough to highlight a search hit near the right place, not
  exact.

  The page size is the record's `width`/`height`; without them, what the
  region boxes span; without any, `nil` (and a page-covering block of no
  size).
  """

  alias GlamScribe.IIIF.Annotations

  @type box :: {integer, integer, integer, integer}
  @type word :: %{text: String.t(), box: box}
  @type line :: %{box: box, rtl?: boolean, words: [word, ...]}
  @type block :: %{box: box, rtl?: boolean, lines: [line, ...]}
  @type t :: %{width: pos_integer | nil, height: pos_integer | nil, blocks: [block]}

  @doc """
  The layout of a record (nil: an unread page, no blocks).

      iex> GlamScribe.Export.Layout.page(%{"width" => 100, "height" => 40, "text" => "ab c"})
      %{width: 100, height: 40, blocks: [%{box: {0, 0, 100, 40}, rtl?: false, lines: [
        %{box: {0, 0, 100, 40}, rtl?: false, words: [
          %{text: "ab", box: {0, 0, 50, 40}}, %{text: "c", box: {75, 0, 25, 40}}]}]}]}
  """
  @spec page(map | nil) :: t
  def page(nil), do: %{width: nil, height: nil, blocks: []}

  def page(%{} = record) do
    segments = Annotations.segments(record)
    {width, height} = page_size(record, segments)

    blocks =
      segments
      |> Enum.map(fn seg -> {block_box(seg.box, width, height), plain_lines(seg.text)} end)
      |> Enum.reject(fn {_box, lines} -> lines == [] end)
      |> Enum.map(fn {box, lines} -> block(box, lines) end)

    %{width: width, height: height, blocks: blocks}
  end

  defp page_size(%{"width" => w, "height" => h}, _segments)
       when is_integer(w) and is_integer(h) and w > 0 and h > 0,
       do: {w, h}

  # size unknown: what the region boxes span (nil without any)
  defp page_size(_record, segments) do
    boxes = for %{box: {x, y, w, h}} <- segments, do: {x + w, y + h}

    case boxes do
      [] ->
        {nil, nil}

      _ ->
        {boxes |> Enum.map(&elem(&1, 0)) |> Enum.max(),
         boxes |> Enum.map(&elem(&1, 1)) |> Enum.max()}
    end
  end

  defp block_box({_, _, _, _} = box, _w, _h), do: box
  defp block_box(nil, w, h), do: {0, 0, w || 0, h || 0}

  defp block({x, y, w, h} = box, lines) do
    count = length(lines)

    lines =
      lines
      |> Enum.with_index()
      |> Enum.map(fn {words, i} ->
        # lines split the block's height evenly (estimated, see moduledoc)
        top = y + round(i * h / count)
        bottom = y + round((i + 1) * h / count)
        line({x, top, w, bottom - top}, words)
      end)

    %{box: box, rtl?: hd(lines).rtl?, lines: lines}
  end

  defp line({x, y, w, h} = box, words) do
    units = Enum.sum(Enum.map(words, &String.length/1)) + length(words) - 1
    unit = w / max(units, 1)
    rtl? = rtl?(Enum.join(words, " "))

    {words, _} =
      Enum.map_reduce(words, 0, fn word, offset ->
        len = String.length(word)
        start = round(offset * unit)
        stop = round((offset + len) * unit)
        left = if rtl?, do: x + w - stop, else: x + start
        {%{text: word, box: {left, y, stop - start, h}}, offset + len + 1}
      end)

    %{box: box, rtl?: rtl?, words: words}
  end

  @rtl ~r/[\p{Hebrew}\p{Arabic}\p{Syriac}\p{Thaana}\p{Nko}\p{Samaritan}\p{Mandaic}]/u

  @doc """
  Whether a line runs right to left: its first letter is in a
  right-to-left script.

      iex> GlamScribe.Export.Layout.rtl?("1. שלום עולם")
      true
      iex> GlamScribe.Export.Layout.rtl?("Hello שלום")
      false
  """
  def rtl?(line) do
    case Regex.run(~r/\p{L}/u, line) do
      [letter] -> Regex.match?(@rtl, letter)
      nil -> false
    end
  end

  @doc """
  The first of a record's `languages` if it is a well-formed language tag
  (xsd:language, BCP 47's shape), else nil.

      iex> GlamScribe.Export.Layout.language(%{"languages" => ["grc", "la"]})
      "grc"
      iex> GlamScribe.Export.Layout.language(%{"languages" => ["not a tag"]})
      nil
  """
  def language(%{"languages" => [lang | _]}) when is_binary(lang) do
    if Regex.match?(~r/^[A-Za-z]{1,8}(-[A-Za-z0-9]{1,8})*$/, lang), do: lang
  end

  def language(_), do: nil

  @doc """
  A region's (or page's) text as lines of words, markup removed; blank lines
  dropped. Stored text is mostly plain, but some models write Markdown or
  HTML (tables, headings, emphasis): HTML goes through
  `GlamScribe.HtmlText`, and Markdown table pipes and separator rows,
  heading and quote markers, and `**`/`__` emphasis are removed.

      iex> GlamScribe.Export.Layout.plain_lines("## Contents\\n\\n| Chapter | Page |\\n|---|---|\\n| **One** | 5 |")
      [["Contents"], ["Chapter", "Page"], ["One", "5"]]
  """
  def plain_lines(text) when is_binary(text) do
    text =
      if Regex.match?(~r/<\/?[a-z][^>]*>/iu, text),
        do: GlamScribe.HtmlText.to_text(text),
        else: text

    text
    |> String.split(~r/\r\n|\r|\n/u)
    |> Enum.reject(&Regex.match?(~r/^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?\s*$/u, &1))
    |> Enum.map(fn line ->
      line
      |> String.replace(~r/^\s{0,3}(\#{1,6}|>)\s+/u, "")
      |> String.replace(~r/\*\*|__/u, "")
      |> String.replace("|", " ")
      |> String.split()
    end)
    |> Enum.reject(&(&1 == []))
  end

  def plain_lines(_), do: []
end
