defmodule GlamScribe.RegionsTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Regions
  doctest Regions, only: [unrotate: 4]

  test "unrotate/4 undoes each IIIF turn: a box turned and turned back is itself" do
    {w, h} = {200, 100}
    box = [10, 20, 30, 60]
    # turn the box's corners clockwise as IIIF turns the image, then back
    turn = fn
      [x1, y1, x2, y2], 90 -> [h - y2, x1, h - y1, x2]
      [x1, y1, x2, y2], 180 -> [w - x2, h - y2, w - x1, h - y1]
      [x1, y1, x2, y2], 270 -> [y1, w - x2, y2, w - x1]
    end

    for r <- [90, 180, 270], do: assert(Regions.unrotate(turn.(box, r), r, w, h) == box)
    assert Regions.unrotate(box, 0, w, h) == box
  end

  defp r(order, bbox, opts \\ []) do
    %{
      order: order,
      bbox: bbox,
      label: Keyword.get(opts, :label, "text"),
      score: Keyword.get(opts, :score, 0.9)
    }
  end

  describe "geometry" do
    test "area" do
      assert Regions.area([0, 0, 10, 20]) == 200
      assert Regions.area([5, 5, 5, 10]) == 0
      # inverted boxes have no area
      assert Regions.area([10, 10, 0, 0]) == 0
    end

    test "intersection" do
      assert Regions.intersection([0, 0, 10, 10], [5, 5, 15, 15]) == 25
      assert Regions.intersection([0, 0, 10, 10], [20, 20, 30, 30]) == 0
      assert Regions.intersection([0, 0, 10, 10], [10, 0, 20, 10]) == 0
      assert Regions.intersection([0, 0, 10, 10], [2, 2, 4, 4]) == 4
    end

    test "covered" do
      assert Regions.covered([2, 2, 4, 4], [0, 0, 10, 10]) == 1.0
      assert Regions.covered([0, 0, 10, 10], [2, 2, 4, 4]) == 0.04
      assert Regions.covered([0, 0, 10, 10], [5, 0, 15, 10]) == 0.5
      assert Regions.covered([0, 0, 0, 0], [0, 0, 10, 10]) == 0.0
    end

    test "iou" do
      assert Regions.iou([0, 0, 10, 10], [0, 0, 10, 10]) == 1.0
      assert Regions.iou([0, 0, 10, 10], [20, 20, 30, 30]) == 0.0
      assert_in_delta Regions.iou([0, 0, 10, 10], [5, 0, 15, 10]), 50 / 150, 1.0e-9
      assert Regions.iou([0, 0, 0, 0], [0, 0, 0, 0]) == 0.0
    end

    test "iou is symmetric and bounded" do
      :rand.seed(:exsss, {7, 7, 7})

      for _ <- 1..200 do
        a = box()
        b = box()
        v = Regions.iou(a, b)
        assert v == Regions.iou(b, a)
        assert v >= 0.0 and v <= 1.0
      end
    end

    defp box do
      x = :rand.uniform(100)
      y = :rand.uniform(100)
      [x, y, x + :rand.uniform(50), y + :rand.uniform(50)]
    end
  end

  describe "dedupe/1" do
    test "keeps disjoint regions untouched" do
      regions = [r(0, [0, 0, 100, 50]), r(1, [0, 60, 100, 110]), r(2, [0, 120, 100, 170])]
      assert Regions.dedupe(regions) == regions
    end

    test "drops a container holding >= 2 text regions" do
      container = r(0, [0, 0, 100, 200])
      a = r(1, [5, 5, 95, 90])
      b = r(2, [5, 100, 95, 190])
      assert Regions.dedupe([container, a, b]) == [a, b]
    end

    test "a box containing only one text region is not a container, but the inner one is dropped" do
      outer = r(0, [0, 0, 100, 100])
      inner = r(1, [10, 10, 50, 50])
      assert Regions.dedupe([outer, inner]) == [outer]
    end

    test "IoU > 0.6 duplicates keep the higher score" do
      hi = r(0, [0, 0, 100, 100], score: 0.95)
      lo = r(1, [5, 0, 105, 100], score: 0.5)
      assert Regions.dedupe([hi, lo]) == [hi]
      assert Regions.dedupe([lo, hi]) == [hi]

      hi2 = %{hi | order: 1, score: 0.4}
      lo2 = %{lo | order: 0, score: 0.8}
      assert Regions.dedupe([hi2, lo2]) == [lo2]
    end

    test "IoU <= 0.6 overlaps are both kept" do
      a = r(0, [0, 0, 100, 100])
      b = r(1, [50, 0, 150, 100])
      assert Regions.dedupe([a, b]) == [a, b]
    end

    test "drops a box 85% inside another" do
      big = r(0, [0, 0, 100, 100])
      # 90% inside
      mostly = r(1, [10, 0, 110, 50], score: 0.99)
      assert Regions.dedupe([big, mostly]) == [big]
    end

    test "keeps a box only 80% inside another" do
      big = r(0, [0, 0, 100, 100])
      partly = r(1, [20, 0, 120, 10])
      assert Regions.dedupe([big, partly]) == [big, partly]
    end

    test "non-text regions are kept even when overlapping text" do
      text = r(0, [0, 0, 100, 100])
      img = r(1, [0, 0, 100, 100], label: "image")
      fig = r(2, [10, 10, 20, 20], label: "figure")
      assert Regions.dedupe([text, img, fig]) == [text, img, fig]
    end

    test "non-text regions don't make a text region a container" do
      text = r(0, [0, 0, 100, 100])
      i1 = r(1, [10, 10, 20, 20], label: "image")
      i2 = r(2, [30, 30, 40, 40], label: "seal")
      assert Regions.dedupe([text, i1, i2]) == [text, i1, i2]
    end

    test "result is ordered by :order regardless of input order" do
      a = r(2, [0, 0, 10, 10])
      b = r(0, [20, 0, 30, 10])
      img = r(1, [40, 0, 50, 10], label: "image")
      assert Regions.dedupe([a, img, b]) |> Enum.map(& &1.order) == [0, 1, 2]
    end

    test "near-duplicates with equal score: the larger survives" do
      a = r(0, [0, 0, 100, 100], score: 0.9)
      b = r(1, [0, 0, 101, 100], score: 0.9)
      assert Regions.dedupe([a, b]) == [b]
    end

    test "identical boxes with equal score are kept only once" do
      # tie on {score, area} => neither the IoU rule nor the 85%-inside rule
      # fires, so the same text would be transcribed twice
      a = r(0, [0, 0, 100, 100], score: 0.9)
      b = r(1, [0, 0, 100, 100], score: 0.9)
      assert length(Regions.dedupe([a, b])) == 1
    end

    test "empty input" do
      assert Regions.dedupe([]) == []
    end
  end
end
