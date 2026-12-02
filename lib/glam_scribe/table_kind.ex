defmodule GlamScribe.TableKind do
  @moduledoc """
  Table or table of contents? From PP-DocLayoutV3 regions, whoever ran the
  layout model (`GlamScribe.Layout` here, `browser_worker/layout.js` in a
  browser, which sends its regions raw: `GlamScribe.RawClassification`).

  The page classifier has one label for both (`table_or_toc`), but the best
  readers differ: on Chinese pages OvisOCR3 reads TOCs best (cer_w 0.023) and
  tables worst (0.081), while Chandra 2 and the LightOn 3 4B read tables best
  (0.028 / 0.024). PP-DocLayoutV3 labels the two apart (`table`, `toc`).

  A region counts when it is confident (score >= 0.9), big (>= 8% of the page)
  and not mostly covered by text regions (< 50%): low-score "tables" are
  newspaper columns, two-column verse or colour charts, and a "table" drawn
  around a numbered list has its items detected as text inside it. On the eval
  pages this finds 9/10 tables and 2/2 TOCs with no false positives; on 4,768
  sampled collection pages it flags 2.6% as tables (8/9 of a random sample
  really are) and 2.1% as TOCs (6/6).
  """

  @min_score 0.9
  @min_page_frac 0.08
  @max_text_inside 0.5
  @text ~w(text title heading reference footnote aside_text vertical_text)

  @doc ~S"""
  `"table"`, `"toc"` or nil for a page `w` x `h` px with `regions`
  (`%{bbox: [x1, y1, x2, y2], label, score}`, atom or string keys).

      iex> GlamScribe.TableKind.from_regions([%{bbox: [0, 0, 80, 50], label: "toc", score: 0.97}], 100, 100)
      "toc"
  """
  def from_regions(regions, w, h) when is_list(regions) and w > 0 and h > 0 do
    regions = Enum.map(regions, &norm/1)
    page = w * h
    texts = for r <- regions, r.label in @text, do: r.bbox

    fracs =
      for %{label: l, score: s, bbox: b} <- regions,
          l in ["table", "toc"],
          s >= @min_score,
          a = area(b),
          a / page >= @min_page_frac,
          covered(b, texts) / a < @max_text_inside,
          reduce: %{"table" => 0.0, "toc" => 0.0} do
        acc -> Map.update!(acc, l, &(&1 + a / page))
      end

    cond do
      fracs["table"] == 0 and fracs["toc"] == 0 -> nil
      fracs["toc"] >= fracs["table"] -> "toc"
      true -> "table"
    end
  end

  def from_regions(_, _, _), do: nil

  @doc "From a layout result (`%{width, height, regions}`, as `GlamScribe.Layout.detect/2` returns)."
  def from_layout(%{width: w, height: h, regions: r}), do: from_regions(r, w, h)
  def from_layout(%{"width" => w, "height" => h, "regions" => r}), do: from_regions(r, w, h)
  def from_layout(_), do: nil

  defp norm(r) do
    %{
      bbox: r[:bbox] || r["bbox"],
      label: to_string(r[:label] || r["label"]),
      score: r[:score] || r["score"] || 0.0
    }
  end

  defp area([x1, y1, x2, y2]), do: max(0, x2 - x1) * max(0, y2 - y1)

  defp covered(b, texts), do: texts |> Enum.map(&inter(b, &1)) |> Enum.sum()

  defp inter([ax1, ay1, ax2, ay2], [bx1, by1, bx2, by2]),
    do: max(0, min(ax2, bx2) - max(ax1, bx1)) * max(0, min(ay2, by2) - max(ay1, by1))
end
