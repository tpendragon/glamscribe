defmodule GlamScribe.Regions do
  @moduledoc "Geometry helpers for layout regions (bbox = [x1, y1, x2, y2])."

  alias GlamScribe.Layout

  def area([x1, y1, x2, y2]), do: max(x2 - x1, 0) * max(y2 - y1, 0)

  @doc """
  A box found on an image turned `rotation` degrees clockwise (as IIIF
  turns it; the box in the turned image's pixels), back in the unturned
  image's pixels, `w` x `h`.

      iex> GlamScribe.Regions.unrotate([10, 20, 30, 60], 90, 200, 100)
      [20, 70, 60, 90]
      iex> GlamScribe.Regions.unrotate([10, 20, 30, 60], 180, 200, 100)
      [170, 40, 190, 80]
      iex> GlamScribe.Regions.unrotate([10, 20, 30, 60], 270, 200, 100)
      [140, 10, 180, 30]
  """
  def unrotate(box, 0, _w, _h), do: box
  # turned 90: (x, y) -> (h - y, x)
  def unrotate([u1, v1, u2, v2], 90, _w, h), do: [v1, h - u2, v2, h - u1]
  def unrotate([u1, v1, u2, v2], 180, w, h), do: [w - u2, h - v2, w - u1, h - v1]
  # turned 270: (x, y) -> (y, w - x)
  def unrotate([u1, v1, u2, v2], 270, w, _h), do: [w - v2, u1, w - v1, u2]

  def intersection([a1, b1, a2, b2], [c1, d1, c2, d2]) do
    area([max(a1, c1), max(b1, d1), min(a2, c2), min(b2, d2)])
  end

  @doc "Fraction of `inner` covered by `outer`."
  def covered(inner, outer) do
    a = area(inner)
    if a == 0, do: 0.0, else: intersection(inner, outer) / a
  end

  def iou(a, b) do
    i = intersection(a, b)
    u = area(a) + area(b) - i
    if u == 0, do: 0.0, else: i / u
  end

  @doc """
  Remove redundant text regions so no text is transcribed twice:

    * a text region that (mostly) contains >= 2 other text regions is a
      container; drop it and keep the finer regions (they carry the
      model's reading order)
    * of two text regions overlapping with IoU > 0.6, keep the higher score
    * a text region >= 85% inside one other text region is dropped
  """
  def dedupe(regions) do
    {text, other} = Enum.split_with(regions, &Layout.text_label?(&1.label))

    containers =
      for r <- text,
          Enum.count(text, fn o -> o != r and covered(o.bbox, r.bbox) > 0.85 end) >= 2,
          into: MapSet.new(),
          do: r

    text = Enum.reject(text, &MapSet.member?(containers, &1))

    # rank: higher score, then larger area, then earlier position (so exact
    # duplicates keep exactly one)
    indexed = Enum.with_index(text)
    rank = fn {r, i} -> {r.score, area(r.bbox), -i} end

    text =
      indexed
      |> Enum.reject(fn {r, i} = ri ->
        Enum.any?(indexed, fn {o, j} = oj ->
          j != i and
            ((iou(r.bbox, o.bbox) > 0.6 and rank.(oj) > rank.(ri)) or
               (covered(r.bbox, o.bbox) > 0.85 and area(o.bbox) > area(r.bbox)))
        end)
      end)
      |> Enum.map(&elem(&1, 0))

    (text ++ other) |> Enum.sort_by(& &1.order)
  end
end
