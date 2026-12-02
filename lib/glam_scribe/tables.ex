defmodule GlamScribe.Tables do
  @moduledoc """
  Structured table / table-of-contents extraction from recognized text, and
  a table metric for evals.

  Rows are lists of cell strings. Sources understood:

    * Markdown pipe tables (`| a | b |`, separator rows ignored)
    * pipe-joined cells produced by `GlamScribe.HtmlText` from HTML tables
    * TOC lines: `entry text ......... (49)` / `entry 49` / `entry（49）`
      → `["entry", text, "49"]`; other short lines → `["heading", text]`
  """

  alias GlamScribe.Metrics

  @toc_re ~r/^(?<text>.*?\S)[\s\.\x{2026}\x{00B7}\x{22EF}\-_·…]*[\(（\[]?\s*(?<page>\d{1,4})\s*[\)）\]]?\s*$/u

  def extract_rows(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reject(&separator?/1)
    |> Enum.map(&parse_line/1)
  end

  defp separator?(line), do: Regex.match?(~r/^\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?$/u, line)

  defp parse_line(line) do
    cond do
      String.contains?(line, "|") ->
        line
        |> String.trim("|")
        |> String.split("|")
        |> Enum.map(&String.trim/1)
        |> toc_from_cells()

      m = Regex.named_captures(@toc_re, line) ->
        ["entry", clean_entry(m["text"]), m["page"]]

      true ->
        ["heading", line]
    end
  end

  # A 2-cell row whose last cell is a number is a TOC entry in table form.
  # A 2-cell row is a TOC entry only if its first cell is text (has letters)
  # and the second a page number; "| 1990 | 45 |" stays a data row.
  defp toc_from_cells([text, page]) when text != "" do
    with true <- Regex.match?(~r/\p{L}/u, text),
         [_, n] <- Regex.run(~r/^[\(（]?\s*(\d{1,4})\s*[\)）]?$/u, page) do
      ["entry", clean_entry(text), n]
    else
      _ -> [text, page]
    end
  end

  defp toc_from_cells(cells), do: cells

  defp clean_entry(t), do: t |> String.replace(~r/[\s\.…·⋯_\-]+$/u, "") |> String.trim()

  @doc """
  Score recognized `text` against ground-truth tables
  (`%{"tables" => [%{"rows" => [[cell]]}]}`).

  Rows are matched one-to-one greedily by similarity (1 - CER of the
  row's joined cells); `row_f1` is the F1 of summed similarities, and
  `page_acc` is the share of GT TOC entries whose matched row has the
  exact page number.
  """
  def score(text, %{"tables" => tables}) do
    # header rows count as rows: models emit them as table lines too
    gt = Enum.flat_map(tables, fn t -> List.wrap(t["header"] && [t["header"]]) ++ t["rows"] end)
    text = text || ""

    text =
      if Regex.match?(~r/<t(able|r|d)\b/iu, text),
        do: GlamScribe.HtmlText.to_text(text),
        else: text

    hyp = extract_rows(text)

    pairs =
      for {g, gi} <- Enum.with_index(gt), {h, hi} <- Enum.with_index(hyp) do
        {sim(g, h), gi, hi}
      end
      |> Enum.filter(fn {s, _, _} -> s > 0.3 end)
      |> Enum.sort_by(fn {s, _, _} -> -s end)

    {matches, _, _} =
      Enum.reduce(pairs, {[], MapSet.new(), MapSet.new()}, fn {s, gi, hi}, {acc, ug, uh} ->
        if gi in ug or hi in uh,
          do: {acc, ug, uh},
          else: {[{s, gi, hi} | acc], MapSet.put(ug, gi), MapSet.put(uh, hi)}
      end)

    total = matches |> Enum.map(&elem(&1, 0)) |> Enum.sum()
    p = if hyp == [], do: 0.0, else: total / length(hyp)
    r = if gt == [], do: 0.0, else: total / length(gt)

    toc_gt =
      gt |> Enum.with_index() |> Enum.filter(fn {row, _} -> match?(["entry", _, _], row) end)

    page_ok =
      Enum.count(toc_gt, fn {["entry", _, page], gi} ->
        case Enum.find(matches, fn {_, g, _} -> g == gi end) do
          {_, _, hi} -> List.last(Enum.at(hyp, hi)) == page
          nil -> false
        end
      end)

    %{
      row_f1: if(p + r == 0, do: 0.0, else: Float.round(2 * p * r / (p + r), 4)),
      page_acc: if(toc_gt == [], do: nil, else: Float.round(page_ok / length(toc_gt), 4)),
      gt_rows: length(gt),
      hyp_rows: length(hyp)
    }
  end

  defp sim(g, h) do
    gs = Enum.join(g, " | ")
    hs = Enum.join(h, " | ")
    1.0 - min(Metrics.score(hs, gs).cer, 1.0)
  end
end
