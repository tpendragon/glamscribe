defmodule GlamScribe.Export.AltoTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Export.Alto

  doctest GlamScribe.Export.Alto

  @ns "http://www.loc.gov/standards/alto/ns-v4#"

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
        "languages" => ["en"],
        "provenance" => %{"models" => ["model-a", "model-b"]},
        "updated_at" => "2026-12-01T10:00:00Z"
      },
      attrs
    )
  end

  defp region(id, [x, y, w, h], text),
    do: %{"id" => id, "bbox" => [x, y, w, h], "text" => text, "label" => "text"}

  # xmerl reads the bytes and decodes them as the declaration says (UTF-8)
  defp parse(xml), do: xml |> :binary.bin_to_list() |> :xmerl_scan.string(quiet: true) |> elem(0)

  defp xpath(doc, path), do: :xmerl_xpath.string(String.to_charlist(path), doc)

  defp attr(el, name) do
    {:xmlElement, _, _, _, _, _, _, attrs, _, _, _, _} = el

    Enum.find_value(attrs, fn {:xmlAttribute, n, _, _, _, _, _, _, v, _} ->
      if to_string(n) == name, do: v |> :unicode.characters_to_binary()
    end)
  end

  defp num(el, name), do: el |> attr(name) |> String.to_integer()

  defp local(name), do: "*[local-name()='#{name}']"

  defp all(doc, names), do: xpath(doc, "//" <> Enum.map_join(names, "/", &local/1))

  defp contents(doc), do: doc |> all(~w(String)) |> Enum.map(&attr(&1, "CONTENT"))

  test "structure: namespace, description, page size, a block per region in reading order" do
    xml =
      record(%{
        "text" => "Title\n\nBody one\nbody two",
        "regions" => [
          region("r0", [100, 100, 800, 200], "Title"),
          region("r1", [100, 400, 800, 400], "Body one\nbody two")
        ]
      })
      |> Alto.document()

    assert String.starts_with?(xml, ~s(<?xml version="1.0" encoding="UTF-8"?>))
    doc = parse(xml)

    {:xmlElement, :alto, :alto, _, {:xmlNamespace, ns, _}, _, _, _, _, _, _, _} = doc
    assert to_string(ns) == @ns

    assert [{:xmlText, _, _, _, ~c"pixel", _}] =
             xpath(doc, "//#{local("MeasurementUnit")}/text()")

    assert [page] = all(doc, ~w(Page))
    assert attr(page, "ID") == "page_3"
    assert attr(page, "PHYSICAL_IMG_NR") == "3"
    assert {num(page, "WIDTH"), num(page, "HEIGHT")} == {1000, 2000}
    assert attr(page, "LANG") == "en"

    assert [b1, b2] = all(doc, ~w(Page PrintSpace TextBlock))
    assert Enum.map([b1, b2], &{num(&1, "HPOS"), num(&1, "VPOS")}) == [{100, 100}, {100, 400}]
    assert {num(b2, "WIDTH"), num(b2, "HEIGHT")} == {800, 400}

    assert contents(doc) == ["Title", "Body", "one", "body", "two"]
    # a space between words, none at the ends of lines
    assert length(all(doc, ~w(TextLine SP))) == 2

    assert xml =~ "<fileIdentifier fileIdentifierLocation=\"IIIF Image API service\">"
    assert xml =~ "https://images.example.org/iiif/2/p3"
    assert xml =~ "<processingStepSettings>models: model-a, model-b</processingStepSettings>"
    assert xml =~ "<processingDateTime>2026-12-01T10:00:00Z</processingDateTime>"
  end

  test "lines split the block's height evenly; words its width by length" do
    doc =
      record(%{
        "regions" => [region("r0", [100, 300, 900, 300], "aa bbbb\nc\nddd")]
      })
      |> Alto.document()
      |> parse()

    lines = all(doc, ~w(TextBlock TextLine))

    assert Enum.map(
             lines,
             &{num(&1, "HPOS"), num(&1, "VPOS"), num(&1, "WIDTH"), num(&1, "HEIGHT")}
           ) ==
             [{100, 300, 900, 100}, {100, 400, 900, 100}, {100, 500, 900, 100}]

    # "aa bbbb": 7 character widths across 900 px; "bbbb" starts after "aa "
    [aa, bbbb | _] = all(doc, ~w(TextLine String))
    assert {num(aa, "HPOS"), num(aa, "WIDTH")} == {100, 257}
    assert {num(bbbb, "HPOS"), num(bbbb, "WIDTH")} == {486, 514}
    assert num(bbbb, "HPOS") + num(bbbb, "WIDTH") == 1000
    assert num(bbbb, "VPOS") == 300 and num(bbbb, "HEIGHT") == 100
  end

  test "text but no regions: one block covering the page" do
    doc = record(%{"text" => "Whole page\nread at once"}) |> Alto.document() |> parse()

    assert [block] = all(doc, ~w(TextBlock))

    assert {num(block, "HPOS"), num(block, "VPOS"), num(block, "WIDTH"), num(block, "HEIGHT")} ==
             {0, 0, 1000, 2000}

    assert length(all(doc, ~w(TextBlock TextLine))) == 2
    assert contents(doc) == ["Whole", "page", "read", "at", "once"]
  end

  test "regions without area or text are left out; blank region text makes no block" do
    doc =
      record(%{
        "regions" => [
          region("r0", [0, 0, 0, 50], "no area"),
          region("r1", [0, 0, 100, 50], nil),
          region("r2", [0, 0, 100, 50], "|---|---|"),
          region("r3", [10, 20, 100, 50], "kept")
        ]
      })
      |> Alto.document()
      |> parse()

    assert [block] = all(doc, ~w(TextBlock))
    assert attr(block, "ID") == "b_1"
    assert contents(doc) == ["kept"]
  end

  test "an unread page or empty text: a valid page with an empty PrintSpace" do
    for xml <- [Alto.document(nil, canvas_index: 4), Alto.document(record(%{"text" => ""}))] do
      doc = parse(xml)
      assert [_page] = all(doc, ~w(Page))
      assert [_space] = all(doc, ~w(Page PrintSpace))
      assert all(doc, ~w(TextBlock)) == []
    end

    doc = parse(Alto.document(nil, canvas_index: 4))
    [page] = all(doc, ~w(Page))
    assert attr(page, "PHYSICAL_IMG_NR") == "5"
    # no size known: none claimed
    assert attr(page, "WIDTH") == nil
    refute Alto.document(nil, canvas_index: 4) =~ "sourceImageInformation"
    refute Alto.document(nil, canvas_index: 4) =~ "processingStepSettings"
  end

  test "page size unknown: what the regions span" do
    doc =
      record(%{
        "width" => nil,
        "height" => nil,
        "regions" => [region("r0", [10, 20, 300, 400], "x")]
      })
      |> Alto.document()
      |> parse()

    [page] = all(doc, ~w(Page))
    assert {num(page, "WIDTH"), num(page, "HEIGHT")} == {310, 420}

    # nothing to go on: a page-covering block of no size
    doc = record(%{"width" => nil, "height" => nil, "text" => "x"}) |> Alto.document() |> parse()
    [block] = all(doc, ~w(TextBlock))
    assert num(block, "WIDTH") == 0
  end

  test "escaping: ampersands, angle brackets, quotes, control characters" do
    text = ~s(Fish & chips 1<2 x>y "quoted" 'single' \u0001bell\u000B)

    xml =
      record(%{
        "image_service" => "https://images.example.org/iiif?a=1&b=<2>",
        "regions" => [region("r0", [0, 0, 500, 100], text)]
      })
      |> Alto.document()

    doc = parse(xml)

    assert contents(doc) ==
             ["Fish", "&", "chips", "1<2", "x>y", "\"quoted\"", "'single'", "bell"]

    assert xml =~ ~s(CONTENT="&amp;")
    assert xml =~ ~s(CONTENT="1&lt;2")
    assert xml =~ ~s(CONTENT="x&gt;y")
    assert xml =~ ~s(CONTENT="&quot;quoted&quot;")
    assert xml =~ "a=1&amp;b=&lt;2&gt;"
  end

  test "non-Latin scripts; right-to-left lines are laid out from the right" do
    doc =
      record(%{
        "languages" => ["he"],
        "regions" => [
          region("r0", [0, 0, 1000, 100], "שלום עולם"),
          region("r1", [0, 100, 1000, 100], "Ἡ Καθημερινή 東京 مرحبا")
        ]
      })
      |> Alto.document()
      |> parse()

    assert contents(doc) == ["שלום", "עולם", "Ἡ", "Καθημερινή", "東京", "مرحبا"]

    # Hebrew: the first word (in reading order) at the right edge
    [shalom, olam | _] = all(doc, ~w(String))
    assert num(shalom, "HPOS") + num(shalom, "WIDTH") == 1000
    assert num(olam, "HPOS") == 0
    assert num(olam, "HPOS") < num(shalom, "HPOS")

    [page] = all(doc, ~w(Page))
    assert attr(page, "LANG") == "he"
  end

  test "a language that isn't a valid xsd:language is left out" do
    doc = record(%{"languages" => ["not a tag"]}) |> Alto.document() |> parse()
    [page] = all(doc, ~w(Page))
    assert attr(page, "LANG") == nil
  end

  test "plain_lines: HTML and Markdown markup removed" do
    assert Alto.plain_lines("<p>One <b>two</b></p><table><tr><td>a</td><td>b</td></tr></table>") ==
             [["One", "two"], ["a", "b"]]

    assert Alto.plain_lines("> quoted\r\n# Head\n__under__ **bold**") ==
             [["quoted"], ["Head"], ["under", "bold"]]

    assert Alto.plain_lines(nil) == []
    assert Alto.plain_lines("  \n\n ") == []
  end

  @xsd Path.expand("../../support/fixtures/alto/alto-4-4.xsd", __DIR__)

  @tag :tmp_dir
  @tag skip: if(System.find_executable("xmllint"), do: false, else: "needs xmllint")
  test "valid against the ALTO 4.4 schema", %{tmp_dir: dir} do
    docs = [
      record(%{
        "regions" => [
          region("r0", [100, 100, 800, 200], "Fish & <chips> \"q\""),
          region("r1", [100, 400, 800, 400], "שלום עולם\nἩ Καθημερινή")
        ]
      }),
      record(%{"text" => "Whole page\nread at once"}),
      record(%{"width" => nil, "height" => nil, "text" => "x", "languages" => []}),
      nil
    ]

    for {r, i} <- Enum.with_index(docs) do
      path = Path.join(dir, "#{i}.xml")
      File.write!(path, Alto.document(r, canvas_index: 0))

      {out, status} =
        System.cmd("xmllint", ["--noout", "--nonet", "--schema", @xsd, path],
          stderr_to_stdout: true
        )

      assert status == 0, out
    end
  end
end
