defmodule GlamScribe.LanguageTags do
  @moduledoc """
  Catalog language names (as Figgy writes them, e.g. `"Greek, Modern (1453-)"`
  or `"Hebrew; Judeo-Arabic"`) to BCP 47 tags, and the app's script names to
  ISO 15924 codes, for published records and IIIF annotations.

  Unknown names are dropped rather than guessed.
  """

  # most specific first: "Greek, Ancient" before "Greek"
  @languages [
    {~r/greek,\s*ancient|ancient greek/i, "grc"},
    {~r/greek/i, "el"},
    {~r/judeo-arabic/i, "jrb"},
    {~r/arabic/i, "ar"},
    {~r/yiddish/i, "yi"},
    {~r/hebrew/i, "he"},
    {~r/english/i, "en"},
    {~r/spanish/i, "es"},
    {~r/french/i, "fr"},
    {~r/german/i, "de"},
    {~r/italian/i, "it"},
    {~r/latin/i, "la"},
    {~r/portug/i, "pt"},
    {~r/dutch/i, "nl"},
    {~r/russian/i, "ru"},
    {~r/ukrain/i, "uk"},
    {~r/bulgar/i, "bg"},
    {~r/serbian/i, "sr"},
    {~r/polish/i, "pl"},
    {~r/czech/i, "cs"},
    {~r/ottoman/i, "ota"},
    {~r/turkish/i, "tr"},
    {~r/persian|farsi/i, "fa"},
    {~r/urdu/i, "ur"},
    {~r/japanese/i, "ja"},
    {~r/chinese/i, "zh"},
    {~r/korean/i, "ko"}
  ]

  @scripts %{
    "latin" => "Latn",
    "cyrillic" => "Cyrl",
    "arabic" => "Arab",
    "han" => "Hani",
    "kana" => "Hrkt",
    "hangul" => "Hang",
    "greek" => "Grek",
    "hebrew" => "Hebr",
    "devanagari" => "Deva",
    "bengali" => "Beng",
    "gurmukhi" => "Guru",
    "ethiopic" => "Ethi"
  }

  @doc """
  BCP 47 tags for a catalog language string (several languages may be
  separated by `;`), in catalog order, without duplicates.

      iex> GlamScribe.LanguageTags.languages("Hebrew; Judeo-Arabic")
      ["he", "jrb"]

      iex> GlamScribe.LanguageTags.languages("Greek, Modern (1453-)")
      ["el"]

      iex> GlamScribe.LanguageTags.languages(nil)
      []
  """
  def languages(name) when is_binary(name) do
    name
    |> String.split(";")
    |> Enum.flat_map(fn part ->
      Enum.find_value(@languages, [], fn {re, tag} -> if Regex.match?(re, part), do: [tag] end)
    end)
    |> Enum.uniq()
  end

  def languages(names) when is_list(names), do: names |> Enum.join(";") |> languages()
  def languages(_), do: []

  @doc """
  ISO 15924 codes for script names (`"latin"`, `:greek`, ...); unknown and
  `"other"` are dropped.

      iex> GlamScribe.LanguageTags.scripts(["greek", :latin, "other"])
      ["Grek", "Latn"]
  """
  def scripts(list) when is_list(list) do
    list |> Enum.flat_map(&List.wrap(@scripts[to_string(&1)])) |> Enum.uniq()
  end

  def scripts(_), do: []
end
