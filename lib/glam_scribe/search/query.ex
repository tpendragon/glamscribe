defmodule GlamScribe.Search.Query do
  @moduledoc """
  A search's `q`, as terms to find in folded text (`GlamScribe.Search.Fold`).

  Words and `"quoted phrases"`. A word matches at the start of a word, so it
  finds longer words too (`москв` finds `Москва`, `church` finds
  `churches`); a quoted term matches only whole. A term that starts in a
  script written without spaces (Chinese, Japanese, Thai...) matches
  anywhere; an Arabic or Hebrew one may follow an attached particle (`ال`).

  At most #{200} characters and 8 terms; a term needs 2 characters, or 1 in
  a script written without spaces. Terms that don't qualify are dropped.

      iex> GlamScribe.Search.Query.parse(~s(Москва "New  York" a 東))
      [%{text: "new york", exact?: true}, %{text: "москва", exact?: false}, %{text: "东", exact?: false}]
  """
  alias GlamScribe.Search.Fold

  @max_length 200
  @max_terms 8
  @max_bytes 1000

  @doc "The terms of `q` (a list of `%{text, exact?}`, folded), or `[]`."
  def parse(q) when is_binary(q) do
    q = q |> String.slice(0, @max_length) |> cap_bytes()
    quoted = for [_, t] <- Regex.scan(~r/"([^"]*)"/u, q), do: {t, true}

    words =
      for w <-
            q |> String.replace(~r/"[^"]*"/u, " ") |> String.replace("\"", " ") |> String.split(),
          do: {w, false}

    (quoted ++ words)
    |> Enum.map(fn {t, exact?} -> %{text: t |> Fold.fold() |> String.trim(), exact?: exact?} end)
    |> Enum.filter(&long_enough?(&1.text))
    |> Enum.uniq_by(& &1.text)
    |> Enum.take(@max_terms)
  end

  def parse(_), do: []

  # a character may carry any number of combining marks: bytes are capped too
  defp cap_bytes(q) when byte_size(q) <= @max_bytes, do: q

  defp cap_bytes(q) do
    [valid | _] = q |> binary_part(0, @max_bytes) |> String.chunk(:valid)
    valid
  end

  defp long_enough?(""), do: false
  defp long_enough?(t), do: Fold.spaceless?(t) or String.length(t) >= 2
end
