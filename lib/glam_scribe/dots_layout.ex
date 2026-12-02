defmodule GlamScribe.DotsLayout do
  @moduledoc """
  Text from dots.mocr's structured answer (its `prompt_layout_all_en`): a JSON
  array of `{"bbox", "category", "text"}` in reading order, tables as HTML,
  formulas as LaTeX, everything else Markdown. Pictures carry no text.

  Long pages often run out of tokens mid-array, so when the JSON doesn't
  parse, the complete `"text"` strings are pulled out one by one.
  """

  @doc "Plain reading-order text from a dots.mocr layout answer."
  def to_text(answer) when is_binary(answer) do
    case elements(answer) do
      # not JSON at all: the model answered in prose; keep it
      [] -> if String.match?(answer, ~r/\A\s*(```|\[|\{)/u), do: "", else: String.trim(answer)
      els -> join(els)
    end
  end

  defp join(els) do
    els
    |> Enum.reject(&(&1["category"] == "Picture"))
    |> Enum.map(&element_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  @doc "The layout elements: parsed JSON, or the complete ones from a cut-off answer."
  def elements(answer) do
    json = answer |> String.trim() |> strip_fence()

    case Jason.decode(json) do
      {:ok, list} when is_list(list) -> Enum.filter(list, &is_map/1)
      {:ok, %{} = one} -> [one]
      _ -> salvage(json)
    end
  end

  defp strip_fence(s) do
    s
    |> String.replace(~r/\A```(?:json)?\s*/u, "")
    |> String.replace(~r/\s*```\z/u, "")
  end

  # each complete object of the array: {"bbox": [...], "category": "...", "text": "..."}
  @object ~r/\{\s*"bbox"\s*:\s*\[[^\]]*\]\s*,\s*"category"\s*:\s*"([^"]*)"\s*(?:,\s*"text"\s*:\s*("(?:[^"\\]|\\.)*"))?\s*\}/su

  defp salvage(json) do
    for [_ | groups] <- Regex.scan(@object, json) do
      case groups do
        [cat, text] -> %{"category" => cat, "text" => Jason.decode!(text)}
        [cat] -> %{"category" => cat}
      end
    end
  end

  defp element_text(%{"category" => "Table", "text" => t}) when is_binary(t),
    do: GlamScribe.HtmlText.to_text(t)

  defp element_text(%{"text" => t}) when is_binary(t), do: t |> unmarkdown() |> String.trim()
  defp element_text(_), do: ""

  # Markdown emphasis and heading marks aren't on the page
  defp unmarkdown(t) do
    t
    |> String.replace(~r/^\#{1,6}\s+/mu, "")
    |> String.replace(~r/\*\*(.+?)\*\*/su, "\\1")
  end
end
