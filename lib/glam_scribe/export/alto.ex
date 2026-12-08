defmodule GlamScribe.Export.Alto do
  @moduledoc """
  ALTO XML (version 4, `http://www.loc.gov/standards/alto/ns-v4#`) for one
  page, built from its `glam_scribe.page/2` record (`GlamScribe.Dataset`),
  for repository software that imports OCR as ALTO (Islandora, Hyrax,
  CONTENTdm, Fedora, newspaper systems). Served at
  `/iiif/items/:id/canvas/:n/alto.xml` and, a whole item at once, in
  `/items/:id/alto.zip`.

  ## Geometry

  The page, its blocks, lines and words come from
  `GlamScribe.Export.Layout` (shared with `GlamScribe.Export.Hocr`); this
  module only renders them. `MeasurementUnit` is `pixel`: the page's
  full-resolution image pixels, the same space as the IIIF canvas (`Page`
  `WIDTH`/`HEIGHT` are the record's `width`/`height`). One `TextBlock` per
  region with text, in reading order, or, for a page read whole, one block
  covering the page.

  Models give a box per region, not per line or word, so **line and word
  positions are estimated** (see `GlamScribe.Export.Layout`): good enough
  to highlight a search hit near the right place, not exact.

  ## Text

  Markdown and HTML markup is removed (`GlamScribe.Export.Layout.plain_lines/1`).
  Characters XML 1.0 can't carry (most control characters) are dropped;
  the rest is escaped (`GlamScribe.Export.Xml.escape/1`).

  A page without text (not read yet, or blank) is a valid ALTO document
  with an empty `PrintSpace`.
  """

  import GlamScribe.Export.Xml, only: [element: 3, escape: 1]

  alias GlamScribe.Export.Layout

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
    %{width: width, height: height, blocks: blocks} = Layout.page(record)
    n = (record["canvas_index"] || 0) + 1

    blocks =
      blocks
      |> Enum.with_index(1)
      |> Enum.map(fn {block, b} -> text_block(b, block) end)

    page_attrs =
      [{"ID", "page_#{n}"}, {"PHYSICAL_IMG_NR", n}, {"WIDTH", width}, {"HEIGHT", height}] ++
        [{"LANG", Layout.language(record)}]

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

  defp text_block(b, %{box: box, lines: lines}) do
    body =
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {line, l} -> ["\n", text_line(b, l, line)] end)

    [element("TextBlock", [{"ID", "b_#{b}"} | box_attrs(box)], [body, "\n"]), "\n"]
  end

  defp text_line(b, l, %{box: box, words: words}) do
    strings =
      words
      |> Enum.with_index(1)
      |> Enum.map(fn {%{text: word, box: word_box}, k} ->
        element(
          "String",
          [{"ID", "s_#{b}_#{l}_#{k}"}, {"CONTENT", word} | box_attrs(word_box)],
          nil
        )
      end)

    element(
      "TextLine",
      [{"ID", "l_#{b}_#{l}"} | box_attrs(box)],
      Enum.intersperse(strings, "<SP/>")
    )
  end

  defp box_attrs({x, y, w, h}), do: [{"HPOS", x}, {"VPOS", y}, {"WIDTH", w}, {"HEIGHT", h}]
end
