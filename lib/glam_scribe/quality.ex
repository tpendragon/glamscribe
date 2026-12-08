defmodule GlamScribe.Quality do
  @moduledoc """
  Cheap, model-free checks on recognizer output, used to decide whether a
  region (or page) should be escalated to a bigger model.

  Returns `%{ok: boolean, flags: [atom], stats: map}`.
  """

  @doc """
  `ctx` may contain:
    * `:expected_scripts` – list like [:latin], [:cyrillic], [:arabic], [:han]
    * `:region_area`      – fraction of the page the region covers (0..1)
    * `:label`            – layout label of the region
  """
  def assess(%{text: text} = result, ctx \\ %{}) do
    text = text || ""
    len = String.length(text)
    flags = []

    flags = if result[:truncated] || result[:aborted], do: [:truncated | flags], else: flags
    flags = if repetitive?(text), do: [:repetition | flags], else: flags

    # Token-confidence check, only for models whose logprobs are calibrated
    # (set `confidence_threshold` on the model spec; see evals).
    flags =
      case {ctx[:confidence_threshold], result[:confidence]} do
        {t, %{low_rate: lr, n: n}} when is_number(t) and n >= 8 and lr > t ->
          [:low_confidence | flags]

        _ ->
          flags
      end

    flags =
      if len < 2 and text_label?(ctx[:label]) and (ctx[:region_area] || 0) > 0.01,
        do: [:empty | flags],
        else: flags

    # Under-transcription: a big body-text block that came back nearly empty.
    # (~12 chars per 1% of page area is far below any real text block.)
    area = ctx[:region_area] || 0

    flags =
      if len >= 2 and ctx[:label] in ["text", nil] and area > 0.05 and
           :han not in (ctx[:expected_scripts] || []) and
           len < area * 100 * 12,
         do: [:sparse | flags],
         else: flags

    scripts = script_histogram(text)

    flags =
      case ctx[:expected_scripts] do
        nil ->
          flags

        [] ->
          flags

        expected ->
          letters = scripts |> Map.values() |> Enum.sum()
          hits = expected |> Enum.map(&Map.get(scripts, &1, 0)) |> Enum.sum()

          if letters >= 20 and hits / letters < 0.5,
            do: [:wrong_script | flags],
            else: flags
      end

    %{ok: flags == [], flags: Enum.reverse(flags), stats: %{chars: len, scripts: scripts}}
  end

  defp text_label?(nil), do: true

  defp text_label?(l),
    do: l in ~w(text paragraph_title doc_title title vertical_text content abstract
              header footer caption figure_title footnote reference aside_text)

  @doc """
  A reading with characters but not one letter or digit, in any script:
  only punctuation, symbols or marks ("!", "...", "* * *"). No page reads
  like that; it's what a broken run produces. A GPU whose logits come back
  NaN makes greedy decoding pick token 0 every step, and token 0 of the
  Qwen tokenizers (LightOnOCR, Chandra) is "!": the loop is cut to one
  copy, so the whole reading is "!". An empty reading isn't degenerate (a
  blank page has no text).
  """
  def degenerate?(text) when is_binary(text),
    do: String.trim(text) != "" and not Regex.match?(~r/[\p{L}\p{N}]/u, text)

  def degenerate?(_), do: false

  # the shortest read the worker's loop check stops (ocr.js repeatsAtEnd:
  # a block repeated over the last 1024 tokens)
  @loop_span 1024

  @doc """
  A read stuck on one token from its first: at least #{@loop_span} new tokens
  (the browser worker's loop check stops a loop only after that many, and
  keeps one copy of what repeated) yet fewer characters of raw output than
  a tenth of them. A real reading runs 3 to 4 characters a token (a little
  over 1 in Chinese). It's what a GPU computing garbage produces: the same
  token chosen every step (a WebGPU adapter read a page of English print as
  "热线", 1024 tokens of it, that reads correctly on another machine; NaN
  logits give "!", which `degenerate?/1` catches too).
  """
  def stuck?(raw, new_tokens)
      when is_binary(raw) and is_integer(new_tokens) and new_tokens >= @loop_span,
      do: String.length(raw) * 10 < new_tokens

  def stuck?(_, _), do: false

  @doc """
  Detects runaway decoding: a short unit repeated many times in a row, or
  output that compresses suspiciously well.
  """
  def repetitive?(text) when byte_size(text) < 80, do: false

  def repetitive?(text) do
    run_repeat?(text) or compress_ratio(text) < 0.12
  end

  # some unit of 1..60 chars repeated >= 8 times consecutively (and >= 120 chars total)
  defp run_repeat?(text) do
    Regex.match?(~r/(.{1,60}?)\1{7,}/us, text) and
      Regex.scan(~r/(.{1,60}?)\1{7,}/us, text)
      |> Enum.any?(fn [whole | _] -> String.length(whole) >= 120 end)
  end

  def compress_ratio(text) do
    if byte_size(text) < 400, do: 1.0, else: byte_size(:zlib.compress(text)) / byte_size(text)
  end

  @doc "Count letters per script."
  def script_histogram(text) do
    text
    |> String.to_charlist()
    |> Enum.reduce(%{}, fn cp, acc ->
      case script(cp) do
        nil -> acc
        s -> Map.update(acc, s, 1, &(&1 + 1))
      end
    end)
  end

  defp script(cp) when cp in ?a..?z or cp in ?A..?Z or cp in 0xC0..0x24F, do: :latin
  defp script(cp) when cp in 0x0400..0x04FF, do: :cyrillic

  defp script(cp)
       when cp in 0x0600..0x06FF or cp in 0x0750..0x077F or cp in 0xFB50..0xFDFF or
              cp in 0xFE70..0xFEFF,
       do: :arabic

  defp script(cp) when cp in 0x0590..0x05FF, do: :hebrew
  defp script(cp) when cp in 0x3040..0x30FF, do: :kana

  defp script(cp)
       when cp in 0x4E00..0x9FFF or cp in 0x3400..0x4DBF or cp in 0xF900..0xFAFF or
              cp in 0x20000..0x2FFFF,
       do: :han

  defp script(cp) when cp in 0xAC00..0xD7AF, do: :hangul
  defp script(cp) when cp in 0x0370..0x03FF, do: :greek
  defp script(_), do: nil

  @doc "Map a language name/code (from IIIF metadata) to expected scripts."
  def scripts_for_language(nil), do: nil

  def scripts_for_language(lang) do
    l = String.downcase(lang)

    cond do
      l =~ ~r/russian|ukrain|belarus|bulgar|serbian|^ru|^uk/ -> [:cyrillic]
      l =~ ~r/arabic|persian|farsi|ottoman|urdu|^ar|^fa/ -> [:arabic]
      l =~ ~r/japanese|^ja/ -> [:han, :kana]
      l =~ ~r/chinese|^zh/ -> [:han]
      l =~ ~r/korean/ -> [:hangul, :han]
      l =~ ~r/hebrew|yiddish/ -> [:hebrew]
      l =~ ~r/greek/ -> [:greek]
      l =~ ~r/english|french|german|spanish|italian|latin|portug|dutch|^en/ -> [:latin]
      true -> nil
    end
  end
end
