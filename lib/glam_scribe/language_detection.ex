defmodule GlamScribe.LanguageDetection do
  @moduledoc """
  The language of OCR text, for items whose catalog record names none
  (`GlamScribe.ItemLanguage`): routing picks a model by language within the
  Latin script (English and Spanish print, Latin manuscripts;
  `GlamScribe.RoutingPolicy`), so a book whose record leaves the language
  out would otherwise fall through to the generic print route.

  Only Latin-script languages: other scripts are routed by the script model
  alone. Paasaa (a port of franc: character trigrams) chooses among the
  major ones; near relatives it can't tell apart on OCR text (Scots for
  English, Galician for Spanish) are left out, as franc confuses them on our
  own eval pages. Franc has no Latin, so Latin is recognized first by its
  function words.
  """

  # ISO 639-3 (Paasaa) => the name a catalog record would give
  @names %{
    "eng" => "English",
    "spa" => "Spanish",
    "por" => "Portuguese",
    "fra" => "French",
    "deu" => "German",
    "ita" => "Italian",
    "nld" => "Dutch",
    "cat" => "Catalan",
    "pol" => "Polish",
    "ces" => "Czech",
    "hun" => "Hungarian",
    "swe" => "Swedish",
    "dan" => "Danish",
    "nob" => "Norwegian",
    "fin" => "Finnish",
    "tur" => "Turkish"
  }

  # words common in Latin and rare as words in the languages above (no
  # "et", "est", "qui", "in", "de", "a", "per", "non": French, Italian or
  # Spanish have them too)
  @latin ~w(ad cum quod quae sed ut enim autem sunt eius esse quia etiam ita
            tamen nec vel aut hoc quam sicut super inter ab ex nobis eorum eum
            eam ille illa omnes omnia atque quoque ergo igitur unde ubi apud
            secundum quidem nisi neque dei deus domini dominus ibi iam sibi)
         |> MapSet.new()

  # at least this many letters to go on
  @min_letters 300
  # share of words that are Latin function words, above which it's Latin
  @latin_share 0.06

  @doc """
  `{:ok, name}` (e.g. `"English"`, `"Latin"`) or `:unknown`: too little
  text, another script, or a language outside the list.

      iex> GlamScribe.LanguageDetection.detect("too short")
      :unknown
  """
  def detect(text) when is_binary(text) do
    words = Regex.scan(~r/\p{L}+/u, String.downcase(text)) |> List.flatten()
    letters = words |> Enum.map(&String.length/1) |> Enum.sum()

    cond do
      letters < @min_letters ->
        :unknown

      Paasaa.detect_script(text) |> elem(0) != "Latin" ->
        :unknown

      Enum.count(words, &MapSet.member?(@latin, &1)) / length(words) >= @latin_share ->
        {:ok, "Latin"}

      true ->
        # (Paasaa reads the first 4000 characters: those can be in another
        # script, with no language in the list to name)
        with [{code, _} | _] <- Paasaa.all(text, max_length: 4000, whitelist: Map.keys(@names)),
             name when is_binary(name) <- @names[code],
             do: {:ok, name},
             else: (_ -> :unknown)
    end
  end

  def detect(_), do: :unknown
end
