defmodule OcrRunner.HtmlText do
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
end
