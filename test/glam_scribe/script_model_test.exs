defmodule GlamScribe.ScriptModelTest do
  use ExUnit.Case, async: true
  alias GlamScribe.ScriptModel

  @classes ~w(latin cyrillic arabic han kana hangul greek hebrew devanagari bengali gurmukhi ethiopic other none)
  @spec_map %{
    "outputs" => %{"script" => @classes, "orientation" => [0, 90, 180, 270]},
    "windows" => %{"size" => 4, "scales" => [16, 8], "pad_rgb" => [255, 255, 255]},
    "vote" => %{
      "text_min" => 0.5,
      "min_text_windows" => 2,
      "share_min" => 0.15,
      "rotate_votes" => 0.8
    }
  }

  defp p(pairs), do: Enum.map(@classes, &Map.get(pairs, &1, 0.0))

  test "tiles cover the axis with the last window flush with the edge" do
    assert ScriptModel.tiles(100, 224) == [0]
    assert ScriptModel.tiles(224, 224) == [0]
    assert ScriptModel.tiles(1600, 224) == [0, 197, 393, 590, 786, 983, 1179, 1376]
    assert ScriptModel.tiles(500, 224) == [0, 138, 276]
  end

  test "windows: both scales, row-major, small pages padded white" do
    # 16x8 page (w x h): scale 16 -> 4x2 windows of 4px; scale 8 -> 8x4 -> 2x1
    img = StbImage.new(:binary.copy(<<10, 20, 30>>, 16 * 8), {8, 16, 3})
    {n, bin} = ScriptModel.windows(img, @spec_map["windows"])
    assert n == 4 * 2 + 2 * 1
    assert byte_size(bin) == n * 4 * 4 * 3

    tiny = StbImage.new(:binary.copy(<<0, 0, 0>>, 2 * 2), {2, 2, 3})
    {n, bin} = ScriptModel.windows(tiny, %{@spec_map["windows"] | "scales" => [2]})
    assert n == 1
    # top-left pixel is the image, bottom-right is padding
    assert binary_part(bin, 0, 3) == <<0, 0, 0>>
    assert binary_part(bin, byte_size(bin) - 3, 3) == <<255, 255, 255>>
  end

  test "votes scripts by text-weighted share and ignores non-text windows" do
    he = p(%{"hebrew" => 0.9, "none" => 0.1})
    la = p(%{"latin" => 0.8, "none" => 0.2})
    blank = p(%{"none" => 0.95, "latin" => 0.05})
    up = [0.97, 0.01, 0.01, 0.01]

    r = ScriptModel.aggregate([he, he, he, la, blank, blank], List.duplicate(up, 6), @spec_map)
    assert r["has_text"]
    assert r["scripts"] == ["hebrew", "latin"]
    assert r["text_windows"] == 4 and r["windows"] == 6
    assert r["orientation"] == 0 and r["orientation_p"] > 0.99

    # one Latin window among many Hebrew ones stays below the share threshold
    r = ScriptModel.aggregate(List.duplicate(he, 9) ++ [la], List.duplicate(up, 10), @spec_map)
    assert r["scripts"] == ["hebrew"]

    # no script reaches the threshold (ten at 0.1): the top-ranked one is named
    spread = ~w(latin cyrillic arabic greek hebrew ethiopic other bengali devanagari hangul)
    rows = Enum.map(spread, &p(%{&1 => 1.0}))
    r = ScriptModel.aggregate(rows, List.duplicate(up, length(rows)), @spec_map)
    assert r["scripts"] == ["latin"]
  end

  test "too few text windows means no text; Japanese text is han + kana" do
    blank = p(%{"none" => 0.9})

    r =
      ScriptModel.aggregate(
        [blank, p(%{"latin" => 0.9})],
        List.duplicate([1, 0, 0, 0], 2),
        @spec_map
      )

    refute r["has_text"]
    assert r["scripts"] == ["none"]

    ja = p(%{"kana" => 0.9})
    r = ScriptModel.aggregate([ja, ja], List.duplicate([0.1, 0.1, 0.7, 0.1], 2), @spec_map)
    assert r["scripts"] == ["han", "kana"] and r["crop_scripts"] == ["kana"]
    assert r["orientation"] == 180 and r["rotate"] == 180
  end

  test "rotates only when most text windows agree (Hebrew too)" do
    la = p(%{"latin" => 0.9})
    flip = [0.05, 0.05, 0.85, 0.05]
    up = [0.6, 0.1, 0.2, 0.1]

    # 3 of 5 windows say 180 strongly: the summed vote picks 180, but only 60% agree
    r = ScriptModel.aggregate(List.duplicate(la, 5), [flip, flip, flip, up, up], @spec_map)
    assert r["orientation"] == 180 and r["orientation_votes"] == 0.6
    assert r["rotate"] == 0

    r = ScriptModel.aggregate(List.duplicate(la, 5), List.duplicate(flip, 5), @spec_map)
    assert r["rotate"] == 180

    he = p(%{"hebrew" => 0.9})
    r = ScriptModel.aggregate(List.duplicate(he, 5), List.duplicate(flip, 5), @spec_map)
    assert r["orientation"] == 180 and r["rotate"] == 180
  end
end
