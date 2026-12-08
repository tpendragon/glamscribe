defmodule GlamScribe.Export.Alto do
  @moduledoc """
  ALTO XML (version 4, `http://www.loc.gov/standards/alto/ns-v4#`) for one
  page, built from its `glam_scribe.page/2` record (`GlamScribe.Dataset`),
  for repository software that imports OCR as ALTO (Islandora, Hyrax,
  CONTENTdm, Fedora, newspaper systems). Served at
  `/iiif/items/:id/canvas/:n/alto.xml` and, a whole item at once, in
  `/items/:id/alto.zip`.

  ## Geometry

  `MeasurementUnit` is `pixel`: the page's full-resolution image pixels,
  the same space as the IIIF canvas (`Page` `WIDTH`/`HEIGHT` are the
  record's `width`/`height`). Region boxes are the record's `[x, y, w, h]`
  (stored regions are corner boxes in full-size pixels, converted and
  clamped by `GlamScribe.Dataset.regions/1`), so they need no scaling.

  The blocks are `GlamScribe.IIIF.Annotations.segments/1`, the same pieces
  as the IIIF annotations and search: one `TextBlock` per region with text,
  in reading order, or, for a page read whole, one block covering the page.

  Models give a box per region, not per line or word, so **line and word
  positions are estimated**: a block's height is split evenly between its
  lines, and a line's width between its words in proportion to their
  length in characters (from the right edge for right-to-left lines). They
  are good enough to highlight a search hit near the right place, not
  exact.

  ## Text

  Stored text is mostly plain, but some models write Markdown or HTML
  (tables, headings, emphasis). `plain_lines/1` turns it into lines of
  plain words: HTML through `GlamScribe.HtmlText`, Markdown table pipes and
  separator rows, heading and quote markers, and `**`/`__` emphasis
  removed. Characters XML 1.0 can't carry (most control characters) are
  dropped; the rest is escaped.

  A page without text (not read yet, or blank) is a valid ALTO document
  with an empty `PrintSpace`.
  """

  alias GlamScribe.IIIF.Annotations

  @ns "http://www.loc.gov/standards/alto/ns-v4#"
  @schema_location "http://www.loc.gov/standards/alto/ns-v4# http://www.loc.gov/standards/alto/v4/alto-4-4.xsd"

  @doc "The ALTO 4 namespace, also the `profile` of links to ALTO documents."
  def namespace, do: @ns

  @doc """
  Canvas `n`'s ALTO under the forked item's IIIF `base`.

      iex> GlamScribe.Export.Alto.canvas_url("https://example.org/iiif/items/abc", 3)
      "https://example.org/iiif/items/abc/canvas/3/alto.xml"
  """
  def canvas_url(base, n), do: "#{base}/canvas/#{n}/alto.xml"

  @doc """
  The ALTO document for a `glam_scribe.page/2` record, as a binary. `record`
  may be nil (an unread page): give `canvas_index` in `opts` then.

      iex> xml = GlamScribe.Export.Alto.document(%{"canvas_index" => 0, "width" => 100,
      ...>   "height" => 40, "text" => "Fish & chips", "regions" => []})
      iex> xml =~ ~s(<Page ID="page_1" PHYSICAL_IMG_NR="1" WIDTH="100" HEIGHT="40">)
      true
      iex> xml =~ ~s(<String ID="s_1_1_2" CONTENT="&amp;" HPOS="42" VPOS="0" WIDTH="8" HEIGHT="40"/>)
      true
  """
  def document(record, opts \\ [])

  def document(nil, opts),
    do: document(%{"canvas_index" => Keyword.fetch!(opts, :canvas_index)}, opts)

  def document(%{} = record, _opts) do
    segments = Annotations.segments(record)
    {width, height} = page_size(record, segments)
    n = (record["canvas_index"] || 0) + 1

    blocks =
      segments
      |> Enum.map(fn seg -> {block_box(seg.box, width, height), plain_lines(seg.text)} end)
      |> Enum.reject(fn {_box, lines} -> lines == [] end)
      |> Enum.with_index(1)
      |> Enum.map(fn {{box, lines}, b} -> text_block(b, box, lines) end)

    page_attrs =
      [{"ID", "page_#{n}"}, {"PHYSICAL_IMG_NR", n}, {"WIDTH", width}, {"HEIGHT", height}] ++
        lang_attr(record["languages"])

    space_attrs = [
      {"ID", "ps_#{n}"},
      {"HPOS", 0},
      {"VPOS", 0},
      {"WIDTH", width || 0},
      {"HEIGHT", height || 0}
    ]

    [
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n),
      ~s(<alto xmlns="#{@ns}" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" ),
      ~s(xsi:schemaLocation="#{@schema_location}">\n),
      description(record),
      "<Layout>\n",
      element("Page", page_attrs, [
        "\n",
        element("PrintSpace", space_attrs, if(blocks == [], do: [], else: ["\n" | blocks])),
        "\n"
      ]),
      "\n</Layout>\n</alto>\n"
    ]
    |> IO.iodata_to_binary()
  end

  # ---- description -------------------------------------------------------------

  defp description(record) do
    image =
      if is_binary(record["image_service"]),
        do: [
          element("fileIdentifier", [{"fileIdentifierLocation", "IIIF Image API service"}], [
            escape(record["image_service"])
          ])
        ],
        else: []

    canvas =
      if is_binary(record["canvas_id"]),
        do: [
          element("documentIdentifier", [{"documentIdentifierLocation", "IIIF canvas"}], [
            escape(record["canvas_id"])
          ])
        ],
        else: []

    source =
      if image ++ canvas == [],
        do: [],
        else: [element("sourceImageInformation", [], image ++ canvas)]

    [
      "<Description>",
      "<MeasurementUnit>pixel</MeasurementUnit>",
      source,
      processing(record),
      "</Description>\n"
    ]
  end

  defp processing(record) do
    models =
      case get_in(record, ["provenance", "models"]) do
        [_ | _] = models -> Enum.filter(models, &is_binary/1)
        _ -> []
      end

    date =
      if is_binary(record["updated_at"]),
        do: [element("processingDateTime", [], [escape(record["updated_at"])])],
        else: []

    settings =
      if models == [],
        do: [],
        else: [
          element("processingStepSettings", [], [escape("models: " <> Enum.join(models, ", "))])
        ]

    element(
      "Processing",
      [{"ID", "proc_1"}],
      [
        element("processingCategory", [], ["contentGeneration"]),
        date,
        element("processingStepDescription", [], [
          "Text recognition by GlamScribe volunteers' browsers. Line and word positions are estimated from region boxes."
        ]),
        settings,
        element("processingSoftware", [], [
          element("softwareName", [], ["GlamScribe"])
        ])
      ]
    )
  end

  # ---- layout ------------------------------------------------------------------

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

  defp text_block(b, {x, y, w, h}, lines) do
    count = length(lines)

    body =
      lines
      |> Enum.with_index()
      |> Enum.map(fn {words, i} ->
        # lines split the block's height evenly (estimated, see moduledoc)
        top = y + round(i * h / count)
        bottom = y + round((i + 1) * h / count)
        ["\n", text_line(b, i + 1, {x, top, w, bottom - top}, words)]
      end)

    [element("TextBlock", [{"ID", "b_#{b}"} | box_attrs({x, y, w, h})], [body, "\n"]), "\n"]
  end

  defp text_line(b, l, {x, y, w, h} = box, words) do
    units = Enum.sum(Enum.map(words, &String.length/1)) + length(words) - 1
    unit = w / max(units, 1)
    rtl? = rtl?(Enum.join(words, " "))

    {strings, _} =
      words
      |> Enum.with_index(1)
      |> Enum.map_reduce(0, fn {word, k}, offset ->
        len = String.length(word)
        start = round(offset * unit)
        stop = round((offset + len) * unit)
        hpos = if rtl?, do: x + w - stop, else: x + start

        string =
          element(
            "String",
            [
              {"ID", "s_#{b}_#{l}_#{k}"},
              {"CONTENT", word} | box_attrs({hpos, y, stop - start, h})
            ],
            nil
          )

        {string, offset + len + 1}
      end)

    element(
      "TextLine",
      [{"ID", "l_#{b}_#{l}"} | box_attrs(box)],
      Enum.intersperse(strings, "<SP/>")
    )
  end

  defp box_attrs({x, y, w, h}), do: [{"HPOS", x}, {"VPOS", y}, {"WIDTH", w}, {"HEIGHT", h}]

  # xsd:language
  defp lang_attr([lang | _]) when is_binary(lang) do
    if Regex.match?(~r/^[A-Za-z]{1,8}(-[A-Za-z0-9]{1,8})*$/, lang),
      do: [{"LANG", lang}],
      else: []
  end

  defp lang_attr(_), do: []

  @rtl ~r/[\p{Hebrew}\p{Arabic}\p{Syriac}\p{Thaana}\p{Nko}\p{Samaritan}\p{Mandaic}]/u

  @doc """
  Whether a line runs right to left: its first letter is in a
  right-to-left script.

      iex> GlamScribe.Export.Alto.rtl?("1. שלום עולם")
      true
      iex> GlamScribe.Export.Alto.rtl?("Hello שלום")
      false
  """
  def rtl?(line) do
    case Regex.run(~r/\p{L}/u, line) do
      [letter] -> Regex.match?(@rtl, letter)
      nil -> false
    end
  end

  # ---- text --------------------------------------------------------------------

  @doc """
  A region's (or page's) text as lines of words, markup removed (see the
  moduledoc); blank lines dropped.

      iex> GlamScribe.Export.Alto.plain_lines("## Contents\\n\\n| Chapter | Page |\\n|---|---|\\n| **One** | 5 |")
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

  # ---- XML ---------------------------------------------------------------------

  defp element(name, attrs, nil), do: ["<", name, attrs(attrs), "/>"]
  defp element(name, attrs, body), do: ["<", name, attrs(attrs), ">", body, "</", name, ">"]

  defp attrs(attrs) do
    for {k, v} <- attrs, v != nil, do: [" ", k, "=\"", escape(to_string(v)), "\""]
  end

  @doc ~S"""
  Escape text for XML content and (double- or single-quoted) attributes,
  dropping characters XML 1.0 can't carry (control characters other than
  tab, newline and carriage return; unpaired surrogates can't occur in
  valid UTF-8).

      iex> GlamScribe.Export.Alto.escape(~s(a < b & "c" > 'd'\x00\x0B))
      "a &lt; b &amp; &quot;c&quot; &gt; &apos;d&apos;"
  """
  def escape(s) do
    s
    |> String.replace(
      ~r/[^\x{9}\x{A}\x{D}\x{20}-\x{D7FF}\x{E000}-\x{FFFD}\x{10000}-\x{10FFFF}]/u,
      ""
    )
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
