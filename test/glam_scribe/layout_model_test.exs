defmodule GlamScribe.LayoutModelTest do
  use ExUnit.Case, async: true

  alias GlamScribe.LayoutModel

  @n_classes 25
  defp class(raw), do: Enum.find_index(LayoutModel.raw_labels(), &(&1 == raw))

  # Build {1, q, 25} scores, {1, q, 4} boxes, {1, q} votes from a list of
  # queries: %{scores: %{raw_label => score}, box: [x1, y1, x2, y2] (0..1), vote: v}
  defp tensors(queries) do
    scores =
      for q <- queries do
        for c <- 0..(@n_classes - 1) do
          Enum.find_value(q.scores, 0.01, fn {raw, s} -> if class(raw) == c, do: s end)
        end
      end

    {Nx.tensor([scores], type: :f32), Nx.tensor([Enum.map(queries, & &1.box)], type: :f32),
     Nx.tensor([Enum.map(queries, & &1.vote)], type: :f32)}
  end

  defp post(queries, size \\ {1000, 2000}, threshold \\ 0.3) do
    {s, b, v} = tensors(queries)
    LayoutModel.postprocess(s, b, v, size, threshold)
  end

  defp reg(bbox, raw, score),
    do: %{bbox: bbox, raw_label: raw, label: LayoutModel.label_for(raw), score: score}

  describe "postprocess/5" do
    test "keeps pairs above threshold, ordered by ascending order votes" do
      regions =
        post([
          %{scores: %{"text" => 0.9}, box: [0.1, 0.5, 0.9, 0.6], vote: 20.0},
          %{scores: %{"doc_title" => 0.8}, box: [0.1, 0.1, 0.9, 0.2], vote: 3.0},
          %{scores: %{"text" => 0.29}, box: [0.1, 0.7, 0.9, 0.8], vote: 1.0},
          %{scores: %{"number" => 0.5}, box: [0.45, 0.95, 0.55, 0.99], vote: 250.0}
        ])

      assert Enum.map(regions, & &1.raw_label) == ["doc_title", "text", "number"]
      assert Enum.map(regions, & &1.label) == ["title", "text", "page_number"]
    end

    test "scales boxes to the page and clips them" do
      [r] = post([%{scores: %{"text" => 0.9}, box: [-0.1, 0.25, 0.5, 1.2], vote: 0.0}])
      assert r.bbox == [0.0, 500.0, 500.0, 2000.0]
      assert_in_delta r.score, 0.9, 1.0e-6
    end

    test "drops boxes under 2px after clipping" do
      assert post([%{scores: %{"text" => 0.9}, box: [0.5, 0.1, 0.5015, 0.2], vote: 0.0}]) == []
      assert post([%{scores: %{"text" => 0.9}, box: [1.1, 0.1, 1.3, 0.2], vote: 0.0}]) == []
    end

    test "a query scoring over threshold for two classes yields two regions" do
      regions =
        post([%{scores: %{"text" => 0.6, "abstract" => 0.5}, box: [0, 0, 0.5, 0.5], vote: 0.0}])

      assert regions |> Enum.map(& &1.raw_label) |> Enum.sort() == ["abstract", "text"]
    end

    test "caps at the 300 best (query, class) pairs" do
      queries =
        for i <- 0..19 do
          scores = Map.new(LayoutModel.raw_labels(), &{&1, 0.5 + i * 0.01})
          %{scores: scores, box: [0, 0, 0.5, 0.5], vote: i * 1.0}
        end

      regions = post(queries)
      assert length(regions) == 300
      # the 8 weakest queries (8 * 25 = 200 pairs) are the ones cut
      assert Enum.min_by(regions, & &1.score).score > 0.5 + 7 * 0.01 - 1.0e-6
    end

    test "respects a custom threshold" do
      q = [%{scores: %{"text" => 0.45}, box: [0, 0, 0.5, 0.5], vote: 0.0}]
      assert length(post(q, {100, 100}, 0.4)) == 1
      assert post(q, {100, 100}, 0.5) == []
    end
  end

  describe "dedupe/4" do
    test "drops a lower-scoring cross-label duplicate (IoU > 0.7)" do
      regions = [reg([0, 0, 100, 100], "text", 0.6), reg([0, 0, 100, 98], "abstract", 0.9)]
      assert [%{raw_label: "abstract"}] = LayoutModel.dedupe(regions, 1000, 1000)
    end

    test "drops a same-label region contained in a stronger one, keeps other labels" do
      block = reg([0, 0, 200, 400], "text", 0.9)
      column = reg([0, 0, 100, 400], "text", 0.5)
      image = reg([0, 0, 100, 400], "image", 0.5)

      assert LayoutModel.dedupe([column, block, image], 1000, 1000) == [block, image]
    end

    test "drops low-confidence regions covering most of the page" do
      page = reg([0, 0, 1000, 1000], "table", 0.4)
      confident = reg([0, 0, 1000, 1000], "image", 0.6)
      text = reg([100, 100, 200, 200], "text", 0.9)

      assert LayoutModel.dedupe([page, text], 1000, 1000) == [text]
      assert LayoutModel.dedupe([confident, text], 1000, 1000) == [confident, text]
    end

    test "keeps survivors in reading (input) order, not score order" do
      a = reg([0, 0, 100, 100], "text", 0.4)
      b = reg([0, 200, 100, 300], "text", 0.9)
      c = reg([0, 400, 100, 500], "text", 0.6)
      assert LayoutModel.dedupe([a, b, c], 1000, 1000) == [a, b, c]
    end
  end

  describe "xycut_order/2" do
    defp labels(regions), do: Enum.map(regions, & &1.label)

    # two columns of two paragraphs, a header, a footer and a page number
    defp page do
      [
        reg([500, 820, 900, 1500], "text", 0.9) |> Map.put(:label, "R2"),
        reg([0, 100, 400, 800], "text", 0.9) |> Map.put(:label, "L1"),
        reg([100, 1900, 900, 1950], "number", 0.9),
        reg([0, 0, 900, 50], "header", 0.9),
        reg([500, 100, 900, 800], "text", 0.9) |> Map.put(:label, "R1"),
        reg([0, 820, 400, 1500], "text", 0.9) |> Map.put(:label, "L2"),
        reg([0, 1800, 900, 1850], "footer", 0.9)
      ]
    end

    test "ltr reads columns left to right, page furniture around the body" do
      assert labels(LayoutModel.xycut_order(page(), "ltr")) ==
               ~w(header L1 L2 R1 R2 footer page_number)
    end

    test "rtl reads columns right to left" do
      assert labels(LayoutModel.xycut_order(page(), "rtl")) ==
               ~w(header R1 R2 L1 L2 footer page_number)
    end

    test "auto picks vertical_rtl when vertical text dominates" do
      cols = [
        reg([0, 0, 100, 1000], "vertical_text", 0.9) |> Map.put(:label, "left"),
        reg([300, 0, 400, 1000], "vertical_text", 0.9) |> Map.put(:label, "right")
      ]

      assert LayoutModel.guess_direction(cols) == "vertical_rtl"
      assert labels(LayoutModel.xycut_order(cols, "auto")) == ~w(right left)
      assert LayoutModel.guess_direction(page()) == "ltr"
    end

    test "falls back to row-then-x sorting when no cut exists" do
      # a ring of overlapping boxes: no whitespace gap on either axis
      ring = [
        reg([100, 0, 1000, 100], "text", 0.9) |> Map.put(:label, "top"),
        reg([0, 900, 900, 1000], "text", 0.9) |> Map.put(:label, "bottom"),
        reg([900, 50, 1000, 1000], "text", 0.9) |> Map.put(:label, "right"),
        reg([0, 0, 100, 950], "text", 0.9) |> Map.put(:label, "left")
      ]

      assert labels(LayoutModel.xycut_order(ring, "ltr")) == ~w(left top right bottom)
    end

    test "ltr is the default direction" do
      assert LayoutModel.xycut_order(page()) == LayoutModel.xycut_order(page(), "ltr")
    end

    test "vertical text with no clean cut reads columns right to left, then down" do
      ring = [
        reg([100, 0, 1000, 100], "text", 0.9) |> Map.put(:label, "top"),
        reg([0, 900, 900, 1000], "text", 0.9) |> Map.put(:label, "bottom"),
        reg([900, 50, 1000, 1000], "text", 0.9) |> Map.put(:label, "right"),
        reg([0, 0, 100, 950], "text", 0.9) |> Map.put(:label, "left")
      ]

      assert labels(LayoutModel.xycut_order(ring, "vertical_rtl")) ==
               ~w(right top bottom left)
    end

    test "rejects unknown directions" do
      assert_raise ArgumentError, fn -> LayoutModel.xycut_order(page(), "diagonal") end
    end
  end

  test "round_half_even/1 matches Python's round" do
    assert Enum.map([0.5, 1.5, 2.5, -0.5, 2.4999, 2.5001, 7], &LayoutModel.round_half_even/1) ==
             [0, 2, 2, 0, 2, 3, 7]
  end

  test "detect/2 returns an error for undecodable input" do
    assert {:error, _} = LayoutModel.detect("not an image")
  end

  test "postprocess/4 uses the default threshold" do
    {s, b, v} = tensors([%{scores: %{"text" => 0.9}, box: [0.1, 0.1, 0.5, 0.5], vote: 1.0}])
    assert [%{label: "text"}] = LayoutModel.postprocess(s, b, v, {100, 100})
  end

  describe "with the exported ONNX model" do
    @describetag :layout_onnx
    @describetag :eval_images
    @page Path.expand("../../evals/images/he_print__4a88cd39_000.jpg", __DIR__)

    test "detects regions on a real eval page in the service's response shape" do
      assert {:ok, r} = LayoutModel.detect(File.read!(@page))
      assert {r.width, r.height, r.model} == {1290, 2000, "PP-DocLayoutV3"}
      assert is_float(r.elapsed_ms)
      # the Python service finds the same 25 regions on this page
      assert length(r.regions) == 25
      assert Enum.map(r.regions, & &1.order) == Enum.to_list(0..24)

      for reg <- r.regions do
        assert [x1, y1, x2, y2] = reg.bbox
        assert Enum.all?(reg.bbox, &is_integer/1)
        assert 0 <= x1 and x1 < x2 and x2 <= 1290 and 0 <= y1 and y1 < y2 and y2 <= 2000
        assert reg.score >= 0.3
      end

      assert Enum.count(r.regions, &(&1.label == "text")) > 10
    end

    test "xycut ordering returns the same regions" do
      img = File.read!(@page)
      {:ok, model} = LayoutModel.detect(img)
      {:ok, xycut} = LayoutModel.detect(img, order: "xycut", direction: "ltr")
      key = fn r -> r.regions |> Enum.map(&{&1.bbox, &1.label}) |> Enum.sort() end
      assert key.(model) == key.(xycut)
    end
  end
end
