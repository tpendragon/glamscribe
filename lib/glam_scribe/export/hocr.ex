defmodule GlamScribe.Export.Hocr do
  @moduledoc """
  hOCR (version 1.2, <http://kba.github.io/hocr-spec/1.2/>) for one page,
  built from its `glam_scribe.page/2` record (`GlamScribe.Dataset`), for
  software that ingests hOCR (Islandora, the Solr OCR Highlighting plugin,
  Internet Archive-style tooling). Served at
  `/iiif/items/:id/canvas/:n/hocr.html` and, a whole item at once, in
  `/items/:id/hocr.zip`.

  The document is XHTML (well-formed XML, also read by HTML parsers):

    * `<head>`: `ocr-system` (GlamScribe), `ocr-capabilities` (the classes
      this export writes: `ocr_page ocr_carea ocr_par`),
      `ocr-number-of-pages` (1), `ocr-langs` when the record names a
      language; `<html>` has its `lang` and, when the page's first block is
      right to left, `dir="rtl"`.
    * one `div.ocr_page`, its `title` `image "<service>/full/W,H/0/default.jpg";
      bbox 0 0 W H; ppageno N`: the full-size image from the page's IIIF
      image service (`full/max` when the size is unknown; no `image` without
      a service), and `ppageno` counting from 0, the canvas index;
    * per region with text a `div.ocr_carea` at the region's box, holding
      one `p.ocr_par` (the same box, with `lang`, and `dir="rtl"` for
      right-to-left text) whose lines are separated by `<br/>`.

  **Only measured geometry**: the models give a box per region, not per
  line or word, so there are no `ocr_line` or `ocrx_word` elements (both
  optional in hOCR). For word boxes use the ALTO (`GlamScribe.Export.Alto`),
  whose line and word positions are estimated. Every `bbox` is
  `x0 y0 x1 y1` in the page's full-resolution image pixels (the canvas's
  space); blocks, their order and text are `GlamScribe.Export.Layout`'s, as
  in the ALTO.

  A page without text (not read yet, or blank) is a valid document with an
  empty `ocr_page`. Ids are unique within a page and, prefixed by the page
  number, across an item's pages (`par_3_2`: page 3, block 2).
  """

  import GlamScribe.Export.Xml, only: [element: 3, escape: 1]

  alias GlamScribe.Export.Layout

  @capabilities "ocr_page ocr_carea ocr_par"

  @doc "The hOCR spec version this follows, also the `profile` of links to hOCR."
  def profile, do: "http://kba.github.io/hocr-spec/1.2/"

  @doc """
  Canvas `n`'s hOCR under the forked item's IIIF `base`.

      iex> GlamScribe.Export.Hocr.canvas_url("https://example.org/iiif/items/abc", 3)
      "https://example.org/iiif/items/abc/canvas/3/hocr.html"
  """
  def canvas_url(base, n), do: "#{base}/canvas/#{n}/hocr.html"

  @doc """
  The hOCR document for a `glam_scribe.page/2` record, as a binary. `record`
  may be nil (an unread page): give `canvas_index` in `opts` then.

      iex> html = GlamScribe.Export.Hocr.document(%{"canvas_index" => 0, "width" => 100,
      ...>   "height" => 40, "text" => "Fish & chips", "regions" => []})
      iex> html =~ ~s(<div class="ocr_page" id="page_1" title="bbox 0 0 100 40; ppageno 0">)
      true
      iex> html =~ ~s(<p class="ocr_par" id="par_1_1" title="bbox 0 0 100 40">Fish &amp; chips</p>)
      true
  """
  def document(record, opts \\ [])

  def document(nil, opts),
    do: document(%{"canvas_index" => Keyword.fetch!(opts, :canvas_index)}, opts)

  def document(%{} = record, _opts) do
    %{width: width, height: height, blocks: blocks} = Layout.page(record)
    index = record["canvas_index"] || 0
    n = index + 1
    lang = Layout.language(record)
    rtl? = match?([%{rtl?: true} | _], blocks)

    page_title =
      [
        image(record),
        if(width, do: "bbox 0 0 #{width} #{height}"),
        "ppageno #{index}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("; ")

    areas =
      blocks
      |> Enum.with_index(1)
      |> Enum.map(fn {block, b} -> ["\n", carea(n, b, block, lang)] end)

    [
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n),
      "<!DOCTYPE html>\n",
      element(
        "html",
        [
          {"xmlns", "http://www.w3.org/1999/xhtml"},
          {"xml:lang", lang},
          {"lang", lang},
          {"dir", if(rtl?, do: "rtl")}
        ],
        ["\n", head(record, index, lang), "\n", body(n, page_title, areas), "\n"]
      ),
      "\n"
    ]
    |> IO.iodata_to_binary()
  end

  defp head(record, index, lang) do
    element("head", [], [
      "\n",
      element(
        "meta",
        [{"http-equiv", "Content-Type"}, {"content", "text/html; charset=utf-8"}],
        nil
      ),
      "\n",
      element("title", [], [escape(title(record, index))]),
      "\n",
      meta("ocr-system", "GlamScribe"),
      meta("ocr-capabilities", @capabilities),
      meta("ocr-number-of-pages", "1"),
      if(lang, do: meta("ocr-langs", lang), else: [])
    ])
  end

  defp meta(name, content),
    do: [element("meta", [{"name", name}, {"content", content}], nil), "\n"]

  defp title(%{"canvas_id" => id}, _index) when is_binary(id), do: "OCR of #{id}"
  defp title(_record, index), do: "OCR of canvas #{index}"

  defp body(n, page_title, areas) do
    element("body", [], [
      "\n",
      element(
        "div",
        [{"class", "ocr_page"}, {"id", "page_#{n}"}, {"title", page_title}],
        if(areas == [], do: [], else: [areas, "\n"])
      ),
      "\n"
    ])
  end

  # hOCR's `image` property: the page image at full size from its IIIF
  # image service (`w,h` is valid in Image API 2 and 3 and matches the
  # bboxes' full-resolution pixels; `max` when the size is unknown), in
  # double quotes (a quote in it percent-encoded so it can't end the
  # string). No service, no image: a canvas id isn't one.
  defp image(%{"image_service" => service} = record) when is_binary(service) do
    size =
      case record do
        %{"width" => w, "height" => h} when is_integer(w) and is_integer(h) and w > 0 and h > 0 ->
          "#{w},#{h}"

        _ ->
          "max"
      end

    url = "#{String.trim_trailing(service, "/")}/full/#{size}/0/default.jpg"
    ~s(image "#{String.replace(url, "\"", "%22")}")
  end

  defp image(_record), do: nil

  # only the region's box is measured: its lines are text, split by <br/>
  defp carea(n, b, %{box: box, rtl?: rtl?, lines: lines}, lang) do
    text =
      lines
      |> Enum.map(fn %{words: words} -> words |> Enum.map_join(" ", & &1.text) |> escape() end)
      |> Enum.intersperse("<br/>\n")

    element("div", [{"class", "ocr_carea"}, {"id", "block_#{n}_#{b}"}, {"title", bbox(box)}], [
      "\n",
      element(
        "p",
        [
          {"class", "ocr_par"},
          {"id", "par_#{n}_#{b}"},
          {"lang", lang},
          {"dir", if(rtl?, do: "rtl")},
          {"title", bbox(box)}
        ],
        text
      ),
      "\n"
    ])
  end

  defp bbox({x, y, w, h}), do: "bbox #{x} #{y} #{x + w} #{y + h}"
end
