defmodule GlamScribe.Export.LayoutTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Export.Layout

  doctest GlamScribe.Export.Layout
  doctest GlamScribe.Export.Xml

  defp region(id, [x, y, w, h], text),
    do: %{"id" => id, "bbox" => [x, y, w, h], "text" => text, "label" => "text"}

  test "blocks in reading order; lines split the height, words the width" do
    page =
      Layout.page(%{
        "width" => 1000,
        "height" => 2000,
        "regions" => [
          region("r0", [100, 300, 900, 300], "aa bbbb\nc\nddd"),
          region("r1", [0, 0, 0, 10], "no area"),
          region("r2", [5, 5, 10, 10], "|---|"),
          region("r3", [0, 700, 1000, 100], "שלום עולם")
        ]
      })

    assert {page.width, page.height} == {1000, 2000}
    assert [b1, b2] = page.blocks
    assert b1.box == {100, 300, 900, 300} and not b1.rtl?

    assert Enum.map(b1.lines, & &1.box) == [
             {100, 300, 900, 100},
             {100, 400, 900, 100},
             {100, 500, 900, 100}
           ]

    [%{words: [aa, bbbb]} | _] = b1.lines
    assert aa == %{text: "aa", box: {100, 300, 257, 100}}
    assert bbbb == %{text: "bbbb", box: {486, 300, 514, 100}}

    # right to left: the first word at the right edge
    assert b2.rtl?
    [%{rtl?: true, words: [shalom, olam]}] = b2.lines
    assert shalom.box == {556, 700, 444, 100}
    assert olam.box == {0, 700, 444, 100}
  end

  test "page size: the record's, else what the regions span, else none" do
    assert %{width: 310, height: 420} =
             Layout.page(%{"width" => nil, "regions" => [region("r0", [10, 20, 300, 400], "x")]})

    assert %{width: nil, height: nil, blocks: [%{box: {0, 0, 0, 0}}]} =
             Layout.page(%{"text" => "x"})

    assert Layout.page(nil) == %{width: nil, height: nil, blocks: []}
    assert %{blocks: []} = Layout.page(%{"width" => 5, "height" => 5, "text" => ""})
  end

  test "language: the first, when well formed" do
    assert Layout.language(%{"languages" => ["en-GB"]}) == "en-GB"
    assert Layout.language(%{"languages" => []}) == nil
    assert Layout.language(%{"languages" => [7]}) == nil
    assert Layout.language(%{}) == nil
  end

  test "plain_lines: HTML and Markdown markup removed" do
    assert Layout.plain_lines("<p>One <b>two</b></p><table><tr><td>a</td><td>b</td></tr></table>") ==
             [["One", "two"], ["a", "b"]]

    assert Layout.plain_lines("> quoted\r\n# Head\n__under__ **bold**") ==
             [["quoted"], ["Head"], ["under", "bold"]]

    assert Layout.plain_lines(nil) == []
    assert Layout.plain_lines("  \n\n ") == []
  end
end
