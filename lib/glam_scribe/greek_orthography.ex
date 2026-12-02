defmodule GlamScribe.GreekOrthography do
  @moduledoc """
  Polytonic or monotonic Greek, from an item's catalog record.

  Greek was printed polytonic (breathings, three accents) until the 1982
  reform made monotonic (one accent) official. The browser models read
  monotonic Greek well and fail on polytonic (see `browser_worker/FINDINGS.md`),
  so routing tells them apart. A page can't say which it is before it's read,
  but the catalog usually can:

  1. A Greek-script title using polytonic marks (Unicode Greek Extended,
     U+1F00–U+1FFF) → polytonic.
  2. A catalog year before 1982 (the start of a range) → polytonic.
  3. A Greek-script title without them → monotonic.
  4. A catalog year from 1982 on → monotonic.
  5. Ancient Greek → polytonic.

  Otherwise `nil`: unknown, and routing treats it as polytonic (the careful
  choice). Transliterated titles (most books) carry no signal, so their date
  decides.
  """

  @reform 1982
  @date_keys ["Date", "Date Created", "date", "Date Published", "Created"]

  @doc """
  `"polytonic"`, `"monotonic"` or `nil` for catalog metadata (IIIF label →
  value, values strings or lists of strings) and the catalog language.

      iex> GlamScribe.GreekOrthography.of(%{"Title" => "Ἱστορικὰ μελετήματα"}, "Greek")
      "polytonic"
      iex> GlamScribe.GreekOrthography.of(%{"Title" => "Να σταματήσουν οι εκτελέσεις"}, "Greek")
      "monotonic"
      iex> GlamScribe.GreekOrthography.of(%{"Title" => "Historika meletēmata", "Date" => "1884"}, "Greek")
      "polytonic"
  """
  def of(metadata, language \\ nil) do
    md = metadata || %{}
    title = md |> value("Title") |> Kernel.||("")
    year = year(md)

    cond do
      String.match?(title, ~r/[\x{1F00}-\x{1FFF}]/u) -> "polytonic"
      year && year < @reform -> "polytonic"
      String.match?(title, ~r/[\x{0370}-\x{03FF}]/u) -> "monotonic"
      year -> "monotonic"
      is_binary(language) and language =~ ~r/ancient/i -> "polytonic"
      true -> nil
    end
  end

  @doc "The first four-digit year in the catalog's date fields (the start of a range)."
  def year(md) do
    Enum.find_value(@date_keys, fn k ->
      with v when is_binary(v) <- value(md, k),
           [y] <- Regex.run(~r/(?<!\d)(?:1[5-9]\d\d|20\d\d)(?!\d)/, v),
           do: String.to_integer(y),
           else: (_ -> nil)
    end)
  end

  defp value(md, k) do
    case md[k] do
      [v | _] when is_binary(v) -> v
      v when is_binary(v) -> v
      _ -> nil
    end
  end
end
