defmodule GlamScribe.HtmlText do
  @moduledoc """
  Converts the HTML some OCR models emit (Chandra, olmOCR-style) to the
  plain reading-order text we store. Struck-through text (`<del>`) and image
  descriptions are dropped; block tags become paragraph breaks.
  """

  def to_text(html) do
    html
    |> String.replace(~r/<del\b[^>]*>.*?<\/del>/isu, "")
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
