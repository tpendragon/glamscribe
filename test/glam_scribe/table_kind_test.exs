defmodule GlamScribe.TableKindTest do
  use ExUnit.Case, async: true
  alias GlamScribe.TableKind
  doctest TableKind

  defp r(label, bbox, score \\ 0.96), do: %{bbox: bbox, label: label, score: score}

  test "a confident, big table region with no text inside is a table" do
    assert TableKind.from_regions(
             [r("table", [100, 200, 900, 800]), r("caption", [100, 150, 900, 190])],
             1000,
             1000
           ) ==
             "table"
  end

  test "TOCs win over tables when they cover more of the page" do
    regions = [r("toc", [0, 0, 1000, 600]), r("table", [0, 650, 1000, 800])]
    assert TableKind.from_regions(regions, 1000, 1000) == "toc"

    assert TableKind.from_regions(
             [r("table", [0, 0, 1000, 600]), r("toc", [0, 650, 1000, 800])],
             1000,
             1000
           ) ==
             "table"
  end

  test "low-score, small, and text-filled 'tables' don't count" do
    # newspaper columns, verse, colour charts come out below 0.9
    assert TableKind.from_regions([r("table", [0, 0, 1000, 700], 0.82)], 1000, 1000) == nil
    # a masthead (3% of the page)
    assert TableKind.from_regions([r("table", [0, 0, 300, 100])], 1000, 1000) == nil
    # a box around a numbered list whose items are text regions (85% covered)
    items = for y <- 0..8, do: r("text", [100, 100 + y * 90, 900, 180 + y * 90])
    assert TableKind.from_regions([r("table", [100, 100, 900, 900]) | items], 1000, 1000) == nil
  end

  test "string keys (browser JSON) and no regions" do
    regions = [%{"bbox" => [0, 0, 500, 500], "label" => "toc", "score" => 0.95}]

    assert TableKind.from_layout(%{"width" => 1000, "height" => 1000, "regions" => regions}) ==
             "toc"

    assert TableKind.from_regions([], 1000, 1000) == nil
    assert TableKind.from_layout(nil) == nil
    # a zero-size page can't have area fractions
    assert TableKind.from_layout(%{width: 0, height: 10, regions: []}) == nil
  end
end
