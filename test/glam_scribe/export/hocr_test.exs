defmodule GlamScribe.Export.HocrTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Export.Hocr

  doctest GlamScribe.Export.Hocr

  defp record(attrs) do
    Map.merge(
      %{
        "canvas_index" => 2,
        "canvas_id" => "https://ocr.example.org/iiif/items/X/canvas/2",
        "image_service" => "https://images.example.org/iiif/2/p3",
        "width" => 1000,
        "height" => 2000,
        "text" => "",
        "regions" => [],
        "languages" => ["en"]
      },
      attrs
    )
  end

  defp region(id, [x, y, w, h], text),
    do: %{"id" => id, "bbox" => [x, y, w, h], "text" => text, "label" => "text"}

  # well-formed XML (xmerl raises otherwise); decoded as the declaration says
  defp parse(html),
    do: html |> :binary.bin_to_list() |> :xmerl_scan.string(quiet: true) |> elem(0)

  defp xpath(doc, path), do: :xmerl_xpath.string(String.to_charlist(path), doc)

  defp attr(el, name) do
    {:xmlElement, _, _, _, _, _, _, attrs, _, _, _, _} = el

    Enum.find_value(attrs, fn {:xmlAttribute, n, _, _, _, _, _, _, v, _} ->
      if to_string(n) == name, do: :unicode.characters_to_binary(v)
    end)
  end

  defp class(doc, class),
    do: xpath(doc, "//*[contains(concat(' ', @class, ' '), ' #{class} ')]")

  # each paragraph's lines, as an HTML reader sees them
  defp pars(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("p.ocr_par")
    |> Enum.map(fn p ->
      p
      |> LazyHTML.to_html()
      |> String.split(~r/<br\/?>/)
      |> Enum.map(&(&1 |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()))
    end)
  end

  defp bbox(el) do
    [_, b] = Regex.run(~r/bbox (\d+ \d+ \d+ \d+)/, attr(el, "title"))
    b |> String.split() |> Enum.map(&String.to_integer/1)
  end

  defp meta(doc, name) do
    case xpath(doc, "//*[local-name()='meta'][@name='#{name}']") do
      [m] -> attr(m, "content")
      [] -> nil
    end
  end

  test "an XHTML hOCR page: metadata, a carea/par per region in reading order, no estimates" do
    html =
      record(%{
        "regions" => [
          region("r0", [100, 100, 800, 200], "Title"),
          region("r1", [100, 400, 800, 400], "Body one\nbody   two")
        ]
      })
      |> Hocr.document()

    assert String.starts_with?(html, ~s(<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE html>))
    doc = parse(html)

    {:xmlElement, :html, :html, _, {:xmlNamespace, ns, _}, _, _, _, _, _, _, _} = doc
    assert to_string(ns) == "http://www.w3.org/1999/xhtml"
    assert attr(doc, "lang") == "en"
    assert attr(doc, "xml:lang") == "en"
    assert attr(doc, "dir") == nil

    assert meta(doc, "ocr-system") == "GlamScribe"
    assert meta(doc, "ocr-capabilities") == "ocr_page ocr_carea ocr_par"
    assert meta(doc, "ocr-number-of-pages") == "1"
    assert meta(doc, "ocr-langs") == "en"

    assert [page] = class(doc, "ocr_page")
    assert attr(page, "id") == "page_3"

    assert attr(page, "title") ==
             ~s(image "https://images.example.org/iiif/2/p3/full/1000,2000/0/default.jpg"; ) <>
               "bbox 0 0 1000 2000; ppageno 2"

    # the regions' own boxes, as corners
    assert [a1, a2] = xpath(doc, "//*[@class='ocr_page']/*[@class='ocr_carea']")
    assert Enum.map([a1, a2], &bbox/1) == [[100, 100, 900, 300], [100, 400, 900, 800]]
    assert [p1, p2] = xpath(doc, "//*[@class='ocr_carea']/*[@class='ocr_par']")
    assert Enum.map([p1, p2], &bbox/1) == [[100, 100, 900, 300], [100, 400, 900, 800]]
    assert Enum.map([p1, p2], &attr(&1, "lang")) == ["en", "en"]

    # lines separated by <br/>; nothing finer than a region
    assert pars(html) == [["Title"], ["Body one", "body two"]]
    assert length(xpath(doc, "//*[local-name()='br']")) == 1
    assert class(doc, "ocr_line") == [] and class(doc, "ocrx_word") == []
    refute html =~ "estimated"

    ids = xpath(doc, "//*[@id]") |> Enum.map(&attr(&1, "id"))
    assert Enum.sort(ids) == ["block_3_1", "block_3_2", "page_3", "par_3_1", "par_3_2"]
  end

  test "text but no regions: one area covering the page" do
    html = record(%{"text" => "Whole page\nread at once"}) |> Hocr.document()
    doc = parse(html)
    assert [area] = class(doc, "ocr_carea")
    assert bbox(area) == [0, 0, 1000, 2000]
    assert pars(html) == [["Whole page", "read at once"]]
  end

  test "regions without area or words are left out" do
    html =
      record(%{
        "regions" => [
          region("r0", [0, 0, 0, 50], "no area"),
          region("r1", [0, 0, 100, 50], "|---|---|"),
          region("r2", [10, 20, 100, 50], "kept")
        ]
      })
      |> Hocr.document()

    assert [area] = html |> parse() |> class("ocr_carea")
    assert attr(area, "id") == "block_3_1"
    assert pars(html) == [["kept"]]
  end

  test "an unread page or empty text: a valid page with just the ocr_page" do
    for html <- [Hocr.document(nil, canvas_index: 4), Hocr.document(record(%{"text" => ""}))] do
      doc = parse(html)
      assert [page] = class(doc, "ocr_page")
      assert xpath(page, "*") == []
      assert meta(doc, "ocr-system") == "GlamScribe"
    end

    doc = parse(Hocr.document(nil, canvas_index: 4))
    [page] = class(doc, "ocr_page")
    # nothing known but the canvas number
    assert attr(page, "title") == "ppageno 4"
    assert attr(page, "id") == "page_5"
    assert attr(doc, "lang") == nil
    assert meta(doc, "ocr-langs") == nil

    assert [{:xmlText, _, _, _, ~c"OCR of canvas 4", _}] =
             xpath(doc, "//*[local-name()='title']/text()")
  end

  test "image: the full-size image from the IIIF service, max without a size, none without one" do
    image = fn r ->
      [page] = r |> Hocr.document() |> parse() |> class("ocr_page")
      attr(page, "title") |> String.split("; ") |> hd()
    end

    assert image.(record(%{"image_service" => "https://images.example.org/iiif/3/p9/"})) ==
             ~s(image "https://images.example.org/iiif/3/p9/full/1000,2000/0/default.jpg")

    assert image.(record(%{"width" => nil, "regions" => [region("r0", [0, 0, 5, 5], "x")]})) ==
             ~s(image "https://images.example.org/iiif/2/p3/full/max/0/default.jpg")

    # a canvas id isn't an image
    assert image.(record(%{"image_service" => nil})) == "bbox 0 0 1000 2000"
  end

  test "page size unknown: what the regions span; none at all: no page bbox" do
    doc =
      record(%{
        "width" => nil,
        "height" => nil,
        "regions" => [region("r0", [10, 20, 300, 400], "x")]
      })
      |> Hocr.document()
      |> parse()

    [page] = class(doc, "ocr_page")
    assert bbox(page) == [0, 0, 310, 420]

    doc = %{"canvas_index" => 0, "text" => "x"} |> Hocr.document() |> parse()
    [page] = class(doc, "ocr_page")
    assert attr(page, "title") == "ppageno 0"
    assert [area] = class(doc, "ocr_carea")
    assert bbox(area) == [0, 0, 0, 0]
  end

  test "escaping: text and attribute values" do
    text = ~s(Fish & chips 1&lt;2 x>y "quoted" 'single' \u0001bell)

    html =
      record(%{
        "image_service" => ~s(https://images.example.org/iiif?a=1&b=<2>&c="q"),
        "canvas_id" => "https://ocr.example.org/c?x=<&>",
        "regions" => [
          region("r0", [0, 0, 500, 100], text),
          region("r1", [0, 100, 500, 100], "a <b>c</b> <d")
        ]
      })
      |> Hocr.document()

    doc = parse(html)

    assert pars(html) ==
             [[~s(Fish & chips 1&lt;2 x>y "quoted" 'single' bell)], ["a c <d"]]

    assert html =~
             ~s(>Fish &amp; chips 1&amp;lt;2 x&gt;y &quot;quoted&quot; &apos;single&apos; bell</p>)

    assert html =~ ~s(>a c &lt;d</p>)
    refute html =~ "\u0001"

    [page] = class(doc, "ocr_page")
    # a quote in the URL can't end hOCR's quoted string
    assert attr(page, "title") =~
             ~s(image "https://images.example.org/iiif?a=1&b=<2>&c=%22q%22/full/1000,2000/0/default.jpg";)

    assert html =~ "a=1&amp;b=&lt;2&gt;&amp;c=%22q%22/full"
    assert [{:xmlText, _, _, _, title, _}] = xpath(doc, "//*[local-name()='title']/text()")
    assert to_string(title) == "OCR of https://ocr.example.org/c?x=<&>"
  end

  test "Hebrew and Arabic paragraphs run right to left; Greek left to right" do
    html =
      record(%{
        "languages" => ["he"],
        "regions" => [
          region("r0", [0, 0, 1000, 200], "שלום עולם\nabc שלום"),
          region("r1", [0, 200, 1000, 100], "Ἡ Καθημερινή"),
          region("r2", [0, 300, 1000, 100], "مرحبا بالعالم")
        ]
      })
      |> Hocr.document()

    doc = parse(html)
    assert attr(doc, "dir") == "rtl"
    assert attr(doc, "lang") == "he"

    assert pars(html) == [["שלום עולם", "abc שלום"], ["Ἡ Καθημερινή"], ["مرحبا بالعالم"]]
    assert Enum.map(class(doc, "ocr_par"), &attr(&1, "dir")) == ["rtl", nil, "rtl"]

    lazy = LazyHTML.from_document(html)
    assert lazy |> LazyHTML.query("p.ocr_par[dir=rtl]") |> Enum.count() == 2
  end

  test "a language that isn't a well-formed tag is left out" do
    doc = record(%{"languages" => ["not a tag"], "text" => "x"}) |> Hocr.document() |> parse()
    assert attr(doc, "lang") == nil
    assert Enum.map(class(doc, "ocr_par"), &attr(&1, "lang")) == [nil]
  end
end
