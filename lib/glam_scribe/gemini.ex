defmodule GlamScribe.Gemini do
  @moduledoc """
  Gemini on Vertex AI (`generateContent`), with a hard spend guard.

  Every response's `usageMetadata` is converted to an estimated cost and
  appended to a ledger (`tmp/gemini_ledger.jsonl`). Before each call the
  ledger total is checked against `:gemini_budget_usd`; once it is reached,
  calls return `{:error, :budget_exceeded}` instead of hitting the API.

  Auth uses a short-lived token from `gcloud auth print-access-token`
  (cached ~45 min), so the user's normal gcloud login is all that's needed.
  """

  require Logger

  # USD per 1M tokens, conservative (Pro-tier list prices; thinking billed as output)
  @default_prices %{input: 2.5, output: 15.0}

  def config do
    Application.get_env(:glam_scribe, :gemini, [])
    |> Keyword.merge(
      project: System.get_env("GEMINI_PROJECT", "pulibrary-figgy-storage-1"),
      location: System.get_env("GEMINI_LOCATION", "global")
    )
  end

  @doc """
  Spend cap (USD). Gemini is opt-in: the default is 0.0 (disabled) unless
  `:gemini_budget_usd` is configured or `GEMINI_BUDGET_USD` is set.
  """
  def budget_usd do
    case Application.get_env(:glam_scribe, :gemini_budget_usd) do
      nil ->
        case Float.parse(System.get_env("GEMINI_BUDGET_USD", "")) do
          {v, _} -> v
          :error -> 0.0
        end

      v ->
        v
    end
  end

  def ledger_path,
    do:
      Application.get_env(
        :glam_scribe,
        :gemini_ledger,
        Path.expand("../../tmp/gemini_ledger.jsonl", __DIR__)
      )

  @doc "Total estimated spend recorded in the ledger (USD)."
  def spent do
    case File.read(ledger_path()) do
      {:ok, body} ->
        body
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)
        |> Enum.map(& &1["usd"])
        |> Enum.sum()

      {:error, _} ->
        0.0
    end
  end

  @doc "Estimated cost of one call from Vertex usageMetadata."
  def cost(usage, prices \\ @default_prices) do
    input = usage["promptTokenCount"] || 0
    output = (usage["candidatesTokenCount"] || 0) + (usage["thoughtsTokenCount"] || 0)
    (input * prices.input + output * prices.output) / 1_000_000
  end

  @doc """
  Transcribe `image` (jpeg binary) with `prompt`. Options: `:model`,
  `:max_tokens`, `:thinking_budget`, `:prices`.
  Returns `{:ok, %{text, tokens, truncated, usd}}` or `{:error, reason}`.
  """
  def generate(image, prompt, opts) do
    if spent() >= budget_usd() do
      {:error, :budget_exceeded}
    else
      do_generate(image, prompt, opts)
    end
  end

  defp do_generate(image, prompt, opts) do
    try do
      do_generate!(image, prompt, opts)
    catch
      {:gemini_error, reason} -> {:error, reason}
    end
  end

  defp do_generate!(image, prompt, opts) do
    cfg = config()
    model = Keyword.fetch!(opts, :model)

    url =
      "https://aiplatform.googleapis.com/v1beta1/projects/#{cfg[:project]}/locations/#{cfg[:location]}" <>
        "/publishers/google/models/#{model}:generateContent"

    body = %{
      contents: [
        %{
          role: "user",
          parts: [
            image_part(image, Keyword.get(opts, :media_resolution)),
            %{text: prompt}
          ]
        }
      ],
      generationConfig:
        %{temperature: 0, maxOutputTokens: Keyword.get(opts, :max_tokens, 8192)}
        |> maybe_thinking(Keyword.get(opts, :thinking_budget))
        |> maybe_thinking_level(Keyword.get(opts, :thinking_level))
        |> maybe_schema(Keyword.get(opts, :response_schema))
    }

    with {:ok, %{status: 200, body: resp}} <- post_with_auth(url, body) do
      usage = resp["usageMetadata"] || %{}
      usd = cost(usage, Keyword.get(opts, :prices, @default_prices))
      record(model, usage, usd)
      cand = resp |> Map.get("candidates", []) |> List.first() || %{}

      text =
        cand
        |> get_in(["content", "parts"])
        |> List.wrap()
        |> Enum.reject(&(&1["thought"] == true))
        |> Enum.map_join("", &(&1["text"] || ""))

      # all output spent on reasoning: an error, not an empty transcription
      if text == "" and cand["finishReason"] == "MAX_TOKENS" do
        throw({:gemini_error, :max_tokens_no_output})
      end

      {:ok,
       %{
         text: text,
         tokens: usage["candidatesTokenCount"],
         truncated: cand["finishReason"] == "MAX_TOKENS",
         usd: usd
       }}
    else
      {:ok, %{status: s, body: b}} -> {:error, {:http, s, b}}
      {:error, e} -> {:error, e}
    end
  end

  @doc """
  Image part with optional per-part media resolution. On Gemini 3+/4 only the
  part-level field is honored, and only ULTRA_HIGH raises the image token budget
  above the default (~1.1k → ~2.2k tokens for a page; measured 2026-11-25).
  """
  def image_part(image, res) do
    part = %{inlineData: %{mimeType: "image/jpeg", data: Base.encode64(image)}}

    case res do
      nil -> part
      :high -> Map.put(part, :mediaResolution, %{level: "MEDIA_RESOLUTION_HIGH"})
      :ultra_high -> Map.put(part, :mediaResolution, %{level: "MEDIA_RESOLUTION_ULTRA_HIGH"})
    end
  end

  # Gemini 4 models reject thinkingBudget; they take a level (LOW/MEDIUM/HIGH).
  @doc false
  def maybe_thinking_level(gc, nil), do: gc
  def maybe_thinking_level(gc, level), do: Map.put(gc, :thinkingConfig, %{thinkingLevel: level})

  defp maybe_schema(gc, nil), do: gc

  defp maybe_schema(gc, schema),
    do: Map.merge(gc, %{responseMimeType: "application/json", responseSchema: schema})

  defp maybe_thinking(gc, nil), do: gc
  defp maybe_thinking(gc, budget), do: Map.put(gc, :thinkingConfig, %{thinkingBudget: budget})

  defp record(model, usage, usd) do
    File.mkdir_p!(Path.dirname(ledger_path()))

    line =
      Jason.encode!(%{
        at: DateTime.utc_now(),
        model: model,
        input: usage["promptTokenCount"],
        output: usage["candidatesTokenCount"],
        thoughts: usage["thoughtsTokenCount"],
        usd: Float.round(usd, 6)
      })

    File.write!(ledger_path(), line <> "\n", [:append])
  end

  # POST with a cached token; on 401 (expired token) fetch a fresh one and retry once.
  defp post_with_auth(url, body) do
    with {:ok, token} <- access_token() do
      case do_post(url, body, token) do
        {:ok, %{status: 401}} ->
          with {:ok, fresh} <- fetch_token(), do: do_post(url, body, fresh)

        other ->
          other
      end
    end
  end

  defp do_post(url, body, token) do
    Req.post(GlamScribe.HTTP.new(receive_timeout: 600_000, retry: :transient),
      url: url,
      json: body,
      headers: [{"authorization", "Bearer " <> token}]
    )
  end

  # gcloud may return a token issued earlier than our fetch, so keep the cache short
  defp access_token do
    case :persistent_term.get({__MODULE__, :token}, nil) do
      {tok, at} when is_binary(tok) ->
        if System.monotonic_time(:second) - at < 10 * 60, do: {:ok, tok}, else: fetch_token()

      _ ->
        fetch_token()
    end
  end

  defp fetch_token do
    case System.cmd("gcloud", ["auth", "print-access-token"], stderr_to_stdout: true) do
      {out, 0} ->
        tok = String.trim(out)
        :persistent_term.put({__MODULE__, :token}, {tok, System.monotonic_time(:second)})
        {:ok, tok}

      {out, _} ->
        {:error, {:gcloud_auth, String.slice(out, 0, 300)}}
    end
  end
end
