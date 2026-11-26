defmodule OcrRunner.Volunteer.Client do
  @moduledoc """
  The volunteer side: lease a page from a coordinator, OCR it locally with
  `OcrRunner.PageProcessor`, post the result with provenance. Repeat.

      mix ocr.volunteer --server https://ocr.example.org --token $TOKEN

  Only the image comes from the internet (IIIF); all models run on this
  machine (e.g. `bin/llama` serving GGUF models).
  """

  require Logger
  alias OcrRunner.{Models, PageProcessor}

  @doc """
  Process one unit. Returns `{:ok, page_id}`, `:no_work`, or `{:error, reason}`.
  Options: `:server`, `:token`, `:pipeline` (override the server's choice),
  `:item_id`, `:process` (fun, for tests).
  """
  def run_once(opts) do
    with {:ok, unit} <- lease(opts),
         {:ok, result} <- process(unit, opts),
         :ok <- submit(unit, result, opts) do
      {:ok, unit["page_id"]}
    end
  end

  @doc "Loop until `:max_pages` are done (default: forever), sleeping when idle."
  def run(opts) do
    max = Keyword.get(opts, :max_pages, :infinity)
    idle_ms = Keyword.get(opts, :idle_ms, 30_000)
    loop(opts, max, 0, idle_ms)
  end

  defp loop(_opts, max, done, _idle) when is_integer(max) and done >= max, do: {:ok, done}

  defp loop(opts, max, done, idle_ms) do
    once = opts[:once] == true

    case run_once(opts) do
      {:ok, id} ->
        Logger.info("volunteer: submitted page #{id}")
        loop(opts, max, done + 1, idle_ms)

      :no_work when once ->
        {:ok, done}

      {:error, e} when once ->
        {:error, e}

      other ->
        if other != :no_work, do: Logger.warning("volunteer: #{inspect(other)}")
        Process.sleep(idle_ms)
        loop(opts, max, done, idle_ms)
    end
  end

  defp req(opts) do
    Req.new(
      base_url: Keyword.fetch!(opts, :server),
      auth: {:bearer, Keyword.fetch!(opts, :token)},
      receive_timeout: 60_000,
      retry: :transient
    )
    # tests point this at the Phoenix endpoint in-process
    |> Req.merge(Keyword.get(opts, :req_options, []))
  end

  defp lease(opts) do
    body = if id = opts[:item_id], do: %{item_id: id}, else: %{}

    case Req.post(req(opts), url: "/api/v1/leases", json: body) do
      {:ok, %{status: 200, body: unit}} -> {:ok, unit}
      {:ok, %{status: 204}} -> :no_work
      {:ok, %{status: s, body: b}} -> {:error, {:lease, s, b}}
      {:error, e} -> {:error, e}
    end
  end

  @doc false
  def page_input(unit) do
    %{
      image_service: unit["image_service"],
      width: unit["width"],
      height: unit["height"],
      direction: unit["direction"] || "ltr",
      expected_scripts:
        case unit["expected_scripts"] do
          list when is_list(list) -> Enum.flat_map(list, &safe_atom/1)
          _ -> nil
        end
    }
  end

  # scripts come from a remote server: only accept atoms we already know
  defp safe_atom(s) do
    [String.to_existing_atom(s)]
  rescue
    ArgumentError -> []
  end

  defp process(unit, opts) do
    pipeline = opts[:pipeline] || unit["pipeline"] || "auto"
    fun = Keyword.get(opts, :process, &PageProcessor.process/2)

    case fun.(page_input(unit), pipeline) do
      {:ok, r} -> {:ok, Map.put(r, :pipeline, pipeline)}
      {:error, e} -> {:error, {:process, e}}
    end
  end

  defp submit(unit, r, opts) do
    body = %{
      text: r.text,
      regions: OcrRunner.Evals.json_safe(r.regions),
      pipeline: r.pipeline,
      provenance: provenance(r)
    }

    case Req.post(req(opts), url: "/api/v1/leases/#{unit["page_id"]}", json: body) do
      {:ok, %{status: 201}} -> :ok
      {:ok, %{status: s, body: b}} -> {:error, {:submit, s, b}}
      {:error, e} -> {:error, e}
    end
  end

  @doc "What produced this result: models, runtimes, route, timings. No local URLs."
  def provenance(r) do
    models =
      (r[:regions] || [])
      |> Enum.flat_map(fn reg -> List.wrap(reg[:model] || reg["model"]) end)
      |> Enum.uniq()

    %{
      "client" => "ocr_runner/#{Application.spec(:ocr_runner, :vsn)}",
      "models" =>
        Enum.map(models, fn name ->
          spec = Map.get(Models.all(), name, %{})
          %{"name" => name, "backend" => to_string(spec[:backend]), "weights" => spec[:model]}
        end),
      "route" => OcrRunner.Evals.json_safe(r[:route]),
      "layout_model" => r[:layout_model],
      "elapsed_ms" => r[:elapsed_ms],
      "tiers_used" => OcrRunner.Evals.json_safe(r[:tiers_used]),
      "flagged" => r[:flagged]
    }
  end
end
