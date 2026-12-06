defmodule GlamScribe.Adjudicate do
  @moduledoc """
  Model-as-judge adjudication of ground truth vs a candidate transcription.

  `spans/3` extracts disputed spans from a word diff (consecutive changed
  words, with a few words of context). `judge/3` sends the page image plus
  numbered disputes to a Gemini model with a JSON response schema and returns
  one ruling per span. Rulings are a second opinion to compare with human /
  agent adjudication — never applied to ground truth automatically.
  """

  alias GlamScribe.{Gemini, IIIF, TextDiff}

  @context 4

  @doc """
  Disputed spans between `gt` and `candidate`. Each span:
  `%{id, gt, candidate, before, after, kind}` where kind is `:punctuation`
  (differs only in punctuation/case) or `:words`.
  """
  def spans(gt, candidate, context \\ @context) do
    runs = TextDiff.diff(gt, candidate)

    runs
    |> Enum.with_index()
    |> Enum.chunk_by(fn {{op, _}, _} -> op == :eq end)
    |> Enum.reject(fn [{{op, _}, _} | _] -> op == :eq end)
    |> Enum.map(fn chunk ->
      words = fn op ->
        chunk
        |> Enum.filter(&(elem(elem(&1, 0), 0) == op))
        |> Enum.flat_map(&elem(elem(&1, 0), 1))
      end

      first = chunk |> hd() |> elem(1)
      last = chunk |> List.last() |> elem(1)
      g = Enum.join(words.(:del), " ")
      c = Enum.join(words.(:ins), " ")

      %{
        gt: g,
        candidate: c,
        before: context_words(runs, first - 1, :before, context),
        after: context_words(runs, last + 1, :after, context),
        kind: kind(g, c)
      }
    end)
    |> Enum.with_index(1)
    |> Enum.map(fn {s, i} -> Map.put(s, :id, i) end)
  end

  defp context_words(runs, idx, dir, n) do
    case Enum.at(runs, idx) do
      {:eq, ws} when idx >= 0 ->
        if dir == :before,
          do: ws |> Enum.take(-n) |> Enum.join(" "),
          else: ws |> Enum.take(n) |> Enum.join(" ")

      _ ->
        ""
    end
  end

  defp kind(g, c) do
    strip = &(&1 |> String.downcase() |> String.replace(~r/[[:punct:]\s]/u, ""))
    if strip.(g) == strip.(c), do: :punctuation, else: :words
  end

  @schema %{
    type: "OBJECT",
    properties: %{
      rulings: %{
        type: "ARRAY",
        items: %{
          type: "OBJECT",
          properties: %{
            id: %{type: "INTEGER"},
            ruling: %{
              type: "STRING",
              enum: ["GT_RIGHT", "CANDIDATE_RIGHT", "BOTH_WRONG", "UNDECIDABLE"]
            },
            correct_reading: %{type: "STRING"},
            reason: %{type: "STRING"}
          },
          required: ["id", "ruling", "reason"]
        }
      }
    },
    required: ["rulings"]
  }

  @doc false
  def strip_fences(t),
    do: t |> String.replace(~r/\A\s*```[a-z]*\s*/u, "") |> String.replace(~r/\s*```\s*\z/u, "")

  @doc "Prompt listing the disputes for the judge model."
  def prompt(spans, conventions) do
    items =
      Enum.map_join(spans, "\n", fn s ->
        ~s(#{s.id}. …#{s.before} [A: "#{s.gt}" | B: "#{s.candidate}"] #{s.after}…)
      end)

    """
    You are adjudicating two transcriptions of the attached page image for a scholarly ground-truth \
    dataset. The image is the only authority. For each numbered dispute, reading A comes from the \
    current ground truth and reading B from another transcriber; an empty reading means that \
    transcriber has nothing there. Look closely at exactly that spot on the image and rule:
    GT_RIGHT (A matches the image), CANDIDATE_RIGHT (B matches the image), BOTH_WRONG (give the \
    correct reading), or UNDECIDABLE (the image does not settle it).
    Transcription conventions (follow them when ruling): #{conventions}
    Do not prefer normalized, modernized or "expected" wording — only what is actually written. \
    Give a short visual reason for each ruling.

    Disputes:
    #{items}
    """
  end

  @doc """
  Ask `model` to rule on `spans` for `page` (`%{image_service, width, height}`).
  Returns `{:ok, [ruling]}`.
  """
  def judge(page, spans, opts) do
    model = Keyword.get(opts, :model, "gemini-4-neon")

    conventions =
      Keyword.get(
        opts,
        :conventions,
        "diplomatic; original spelling; legible struck-through text included as ⟦optional⟧"
      )

    with {:ok, img} <-
           IIIF.fetch_image(
             IIIF.region_url(page.image_service, [0, 0, page.width, page.height], 3000)
           ),
         {:ok, res} <-
           Gemini.generate(img, prompt(spans, conventions),
             model: model,
             max_tokens: 16_384,
             media_resolution: :ultra_high,
             response_schema: @schema,
             thinking_level: Keyword.get(opts, :thinking_level, "LOW"),
             prices: Keyword.get(opts, :prices, %{input: 3.0, output: 15.0})
           ),
         {:ok, %{"rulings" => rulings}} <- Jason.decode(strip_fences(res.text)) do
      {:ok, rulings, res.usd}
    else
      {:ok, other} -> {:error, {:unexpected, other}}
      err -> err
    end
  end
end
