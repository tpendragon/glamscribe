defmodule OcrRunner.Regions do
  @moduledoc "Geometry helpers for layout regions (bbox = [x1, y1, x2, y2])."

  alias OcrRunner.Layout

  def area([x1, y1, x2, y2]), do: max(x2 - x1, 0) * max(y2 - y1, 0)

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

    text =
      Enum.reject(text, fn r ->
        Enum.any?(text, fn o ->
          o != r and
            ((iou(r.bbox, o.bbox) > 0.6 and {o.score, area(o.bbox)} > {r.score, area(r.bbox)}) or
               (covered(r.bbox, o.bbox) > 0.85 and area(o.bbox) > area(r.bbox)))
        end)
      end)

    (text ++ other) |> Enum.sort_by(& &1.order)
  end
end
