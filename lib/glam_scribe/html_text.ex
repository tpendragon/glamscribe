defmodule GlamScribe.HtmlText do
  @moduledoc """
  Converts the HTML some OCR models emit (Chandra, olmOCR-style) to the
  plain reading-order text we store. Image descriptions are dropped; block
  tags become paragraph breaks.

  Struck-through text is kept, marked `~~…~~` as in Markdown (`struck/1`):
  crossed-out entries on cards, ledgers and drafts are often what a reader
  is looking for, and the item page draws them struck through. The evals'
  ground truth marks legible struck text optional (`⟦…⟧`) and the metric
  ignores the marks (`GlamScribe.Metrics.normalize/1`), so a reading with
  or without it scores the same.
  """

  def to_text(html) do
    html
    |> struck()
    |> rows_on_one_line()
    |> String.replace(~r/<img\b[^>]*>/iu, "")
    |> String.replace(
      ~r/<div[^>]*data-label="(Image|Figure|Picture|Diagram)"[^>]*>.*?<\/div>/isu,
      ""
    )
    |> String.replace(~r/<math\b[^>]*>(.*?)<\/math>/isu, "\\1")
    |> String.replace(~r/<br\s*\/?>/iu, "\n")
    |> String.replace(~r/<\/(td|th)>/iu, " | ")
    |> String.replace(~r/<\/(p|div|h[1-6]|li|tr|table|pre|ul|ol|caption)>/iu, "\n\n")
    |> String.replace(~r/<[^>]+>/u, "")
    |> unescape()
    |> String.replace(~r/[ \t]+\n/u, "\n")
    |> String.replace(~r/\n{3,}/u, "\n\n")
    |> String.trim()
  end

  @doc ~S"""
  A table's rows each on one line, whatever the HTML's layout: the
  whitespace between table tags dropped (Chandra may put every `<td>` on a
  line of its own), and a line break within a cell (`<br>`, a newline) made
  a space. `to_text/1` then joins a row's cells with `|`, one row a line,
  as `GlamScribe.Tables` reads them.

      iex> GlamScribe.HtmlText.rows_on_one_line("<tr>\n<td>Jan 11<br>paid</td>\n<td>0.50</td>\n</tr>")
      "<tr><td>Jan 11 paid</td><td>0.50</td></tr>"
  """
  def rows_on_one_line(html) do
    html
    |> String.replace(~r/>\s+<(\/?(?:table|thead|tbody|tfoot|tr|td|th)\b)/iu, "><\\1")
    |> then(
      &Regex.replace(~r/(<t[dh]\b[^>]*>)(.*?)(<\/t[dh]>)/isu, &1, fn _, open, inner, close ->
        cell =
          inner
          |> String.replace(~r/<br\s*\/?>/iu, " ")
          |> String.replace(~r/\s+/u, " ")
          |> String.trim()

        open <> cell <> close
      end)
    )
  end

  @doc ~S"""
  Struck-through text (`<del>…</del>`, Markdown `~~…~~`) as `~~…~~`: the
  words kept and marked, and typewriter strike-overs (`xxx`, `///`)
  dropped, since they cover the text rather than being it (a strike that
  covers nothing else is dropped whole).

      iex> GlamScribe.HtmlText.struck("Hotel <del>Malherbe</del> 30")
      "Hotel ~~Malherbe~~ 30"
      iex> GlamScribe.HtmlText.struck("at No ~~Direct, in~~ the Landing")
      "at No ~~Direct, in~~ the Landing"
      iex> GlamScribe.HtmlText.struck("a <del>xxx sentiment xxx</del> b <del>xxxx</del> c")
      "a ~~sentiment~~ b  c"
  """
  def struck(text) do
    text
    |> String.replace(~r/<del\b[^>]*>(.*?)<\/del>/isu, fn m ->
      [_, inner] = Regex.run(~r/<del\b[^>]*>(.*?)<\/del>/isu, m)
      mark(inner)
    end)
    |> String.replace(~r/(?<!~)~~(?=[^~\s])(.+?)(?<=[^~\s])~~(?!~)/su, fn m ->
      m |> binary_part(2, byte_size(m) - 4) |> mark()
    end)
  end

  defp mark(inner) do
    case strike_overs(inner) do
      "" -> ""
      kept -> "~~" <> kept <> "~~"
    end
  end

  # runs of x, / or = typed over a word: the strike-over, not text
  defp strike_overs(s),
    do: s |> String.replace(~r/(?<!\S)(?:[xX]{2,}|\/{2,}|={2,})(?!\S)/u, "") |> String.trim()

  defp unescape(s) do
    s
    |> String.replace("&nbsp;", " ")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&apos;", "'")
    |> String.replace("&amp;", "&")
  end

  @figure ~r/^\s*#+\s*Figure\b/u

  @doc """
  Remove LightOnOCR-style image descriptions: a `### Figure – title` heading,
  an optional `*Type: …*` line, and up to two following description
  paragraphs (stopping at the next heading). Text before the heading in the
  same block is kept. Also drops the 1B model's `![image](…)` placeholders
  and "Note: The image …" paragraphs.
  """
  def strip_figure_descriptions(text) do
    {kept, _skip} =
      text
      # LightOnOCR-2 1B: `![image](image_1.png)` placeholders and a trailing
      # "Note: The image contains …" paragraph
      |> String.replace(~r/!\[[^\]]*\]\([^)]*\)/u, "")
      |> String.split(~r/\n\s*\n/u)
      |> Enum.reject(&Regex.match?(~r/^\s*Note: (The|This) image\b/u, &1))
      |> Enum.reduce({[], 0}, fn block, {acc, skip} ->
        lines = String.split(block, "\n")

        case Enum.find_index(lines, &Regex.match?(@figure, &1)) do
          nil ->
            if skip > 0 and not String.starts_with?(String.trim_leading(block), "#"),
              do: {acc, skip - 1},
              else: {[block | acc], 0}

          i ->
            before = lines |> Enum.take(i) |> Enum.join("\n") |> String.trim()

            after_heading =
              lines
              |> Enum.drop(i + 1)
              |> Enum.reject(&Regex.match?(~r/^\s*\*Type:.*\*\s*$/u, &1))

            # description text in the same block as the heading counts as one paragraph
            skip = if Enum.any?(after_heading, &(String.trim(&1) != "")), do: 1, else: 2
            {if(before == "", do: acc, else: [before | acc]), skip}
        end
      end)

    kept |> Enum.reverse() |> Enum.join("\n\n") |> String.trim()
  end
end
