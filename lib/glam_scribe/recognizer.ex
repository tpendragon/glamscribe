defmodule GlamScribe.Recognizer do
  @moduledoc """
  Calls a vision-language OCR model over HTTP.

  Two wire formats are supported so the same pipeline runs locally and in
  the cloud:

    * `:ollama`  – Ollama's native /api/chat (local dev on a Mac)
    * `:openai`  – OpenAI-compatible /v1/chat/completions (mlx_vlm.server,
                   vLLM, llama.cpp server, Cloud Run / Vertex endpoints)

  A model spec is a map, see `GlamScribe.Models`.
  """

  require Logger

  @type result :: %{
          text: String.t(),
          tokens: non_neg_integer() | nil,
          truncated: boolean(),
          elapsed_ms: non_neg_integer()
        }

  @spec recognize(map(), binary(), keyword()) :: {:ok, result} | {:error, term()}
  def recognize(spec, image, opts \\ []) do
    prompt = Keyword.get(opts, :prompt, spec.prompt)
    max_tokens = Keyword.get(opts, :max_tokens, spec[:max_tokens] || 4096)
    t0 = System.monotonic_time(:millisecond)

    result =
      if spec[:concurrency],
        do:
          GlamScribe.ModelLimiter.run(spec.name, spec.concurrency, fn ->
            call(spec, image, prompt, max_tokens)
          end),
        else: call(spec, image, prompt, max_tokens)

    elapsed = System.monotonic_time(:millisecond) - t0

    case result do
      {:ok, r} -> {:ok, Map.put(r, :elapsed_ms, elapsed)}
      err -> err
    end
  end

  # model specs with `concurrency:` are capped per node (GlamScribe.ModelLimiter)
  defp call(spec, image, prompt, max_tokens) do
    case spec.backend do
      :ollama ->
        ollama(spec, image, prompt, max_tokens)

      :openai ->
        openai(spec, image, prompt, max_tokens)

      :gemini ->
        GlamScribe.Gemini.generate(image, prompt,
          model: spec.model,
          max_tokens: max_tokens,
          thinking_budget: spec[:thinking_budget],
          media_resolution: spec[:media_resolution],
          prices: spec[:prices] || %{input: 2.5, output: 15.0},
          thinking_level: spec[:thinking_level]
        )
    end
  end

  defp ollama(spec, image, prompt, max_tokens) do
    body = %{
      model: spec.model,
      stream: false,
      keep_alive: "30m",
      think: Map.get(spec, :think, false),
      logprobs: Map.get(spec, :logprobs, true),
      options:
        Map.merge(
          %{temperature: 0, num_predict: max_tokens, num_ctx: spec[:num_ctx] || 16_384},
          spec[:options] || %{}
        ),
      messages: [%{role: "user", content: prompt, images: [Base.encode64(image)]}]
    }

    case Req.post(
           GlamScribe.HTTP.new(receive_timeout: spec[:timeout] || 600_000, retry: false),
           url: base_url(spec) <> "/api/chat",
           json: body
         ) do
      {:ok, %{status: 200, body: %{"message" => %{"content" => text}} = b}} ->
        {:ok,
         %{
           text: text,
           tokens: b["eval_count"],
           truncated: b["done_reason"] == "length",
           confidence: confidence(b["logprobs"])
         }}

      # Ollama aborts runaway generations itself; treat as a degenerate result.
      {:ok, %{status: 500, body: %{"error" => "prediction aborted, token repeat limit reached"}}} ->
        {:ok, %{text: "", tokens: nil, truncated: true, aborted: :repeat_limit}}

      {:ok, %{status: s, body: b}} ->
        {:error, {:http, s, b}}

      {:error, e} ->
        {:error, e}
    end
  end

  defp openai(spec, image, prompt, max_tokens) do
    body =
      Map.merge(
        %{
          model: spec.model,
          temperature: 0,
          max_tokens: max_tokens,
          messages: [
            %{
              role: "user",
              # some models (LightOnOCR) are prompted with the image alone
              content:
                [
                  %{
                    type: "image_url",
                    image_url: %{url: "data:image/jpeg;base64," <> Base.encode64(image)}
                  }
                ] ++ if(prompt in [nil, ""], do: [], else: [%{type: "text", text: prompt}])
            }
          ]
        },
        spec[:extra_body] || %{}
      )
      |> then(fn b ->
        if Map.get(spec, :logprobs, true), do: Map.put(b, :logprobs, true), else: b
      end)

    headers =
      case spec[:api_key] do
        nil -> []
        k -> [{"authorization", "Bearer " <> k}]
      end

    case Req.post(
           GlamScribe.HTTP.new(receive_timeout: spec[:timeout] || 600_000, retry: false),
           url: base_url(spec) <> "/v1/chat/completions",
           json: body,
           headers: headers
         ) do
      {:ok, %{status: 200, body: %{"choices" => [c | _]} = b}} ->
        text = get_in(c, ["message", "content"]) || ""

        # A chat template that opened a <think> block (Qwen3.5 family on
        # llama-server) puts the whole transcription in reasoning_content.
        # Fail loudly rather than score an empty page.
        if text == "" and get_in(c, ["message", "reasoning_content"]) not in [nil, ""] do
          {:error, :output_in_reasoning}
        else
          {:ok,
           %{
             text: text,
             tokens: get_in(b, ["usage", "completion_tokens"]),
             truncated: c["finish_reason"] == "length",
             confidence: confidence(get_in(c, ["logprobs", "content"]))
           }}
        end

      {:ok, %{status: s, body: b}} ->
        {:error, {:http, s, b}}

      {:error, e} ->
        {:error, e}
    end
  end

  defp base_url(spec) do
    spec[:url] ||
      case spec.backend do
        :ollama -> Application.get_env(:glam_scribe, :ollama_url, "http://localhost:11434")
        :openai -> Application.get_env(:glam_scribe, :openai_url, "http://localhost:8080")
      end
  end

  @doc """
  Summarize token logprobs: mean logprob, and the share of tokens the model
  was unsure about (p < 0.5). Whitespace/markup tokens are ignored.
  """
  def confidence(nil), do: nil
  def confidence([]), do: nil

  def confidence(lps) when is_list(lps) do
    vals =
      for %{"logprob" => lp} = t <- lps,
          is_number(lp),
          String.trim(t["token"] || "") != "",
          do: lp * 1.0

    case vals do
      [] ->
        nil

      _ ->
        n = length(vals)

        %{
          mean_logprob: Float.round(Enum.sum(vals) / n, 4),
          low_rate: Float.round(Enum.count(vals, &(&1 < :math.log(0.5))) / n, 4),
          min_logprob: Float.round(Enum.min(vals), 3),
          n: n
        }
    end
  end
end
