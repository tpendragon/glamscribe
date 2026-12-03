defmodule GlamScribe.Volunteer.Client do
  @moduledoc """
  The volunteer side: lease a page from a coordinator, OCR it locally with
  `GlamScribe.PageProcessor`, post the result with provenance. Repeat.

      mix ocr.volunteer --server https://ocr.example.org --token $TOKEN

  Only the image comes from the internet (IIIF); all models run on this
  machine (e.g. `native/llama/serve` serving GGUF models). The coordinator runs no
  models. We tell it which routed pipelines we host
  (`GlamScribe.Models.hostable_pipelines/0`, or `:pipelines`) and accept two
  kinds of unit:

    * `"route"` — run the page picker here and send its classification;
    * `"ocr"` — run exactly the pipeline the page's route names (in this
      machine's runtime, e.g. GGUF on llama-server).

  The coordinator rate-limits workers (429 with `Retry-After`): a limited
  lease makes `run/1` wait that long before asking again; a limited result
  or route submission is sent once more after the wait (per-minute limits,
  well within the lease).
  """

  require Logger
  alias GlamScribe.{Models, PageProcessor, Weights}

  @doc """
  Process one unit. Returns `{:ok, page_id}`, `:no_work`,
  `{:rate_limited, seconds}` (leasing; ask again after that long), or
  `{:error, reason}`. Options: `:server`, `:token`, `:pipelines` (what we
  host; default `Models.hostable_pipelines/0`), `:item_id`, `:institutions`
  (domains whose items we prefer; empty: any), `:classify`,
  `:process_route` and `:sleep` (funs, for tests).
  """
  def run_once(opts) do
    with {:ok, unit} <- lease(opts) do
      case unit["task"] do
        "route" ->
          with :ok <- route(unit, opts), do: {:ok, unit["page_id"]}

        _ocr ->
          with {:ok, result} <- process(unit, opts),
               :ok <- submit(unit, result, opts) do
            {:ok, unit["page_id"]}
          end
      end
    end
  end

  # the routing models run here; the coordinator makes the decision from
  # their raw outputs (PageRouter.raw_page/1). A `:classify` function (tests)
  # sends a ready classification instead.
  defp route(unit, opts) do
    with {:ok, body} <- route_body(page_input(unit), opts) do
      case post(opts, "/api/v1/leases/#{unit["page_id"]}", body) do
        {:ok, %{status: 201}} -> :ok
        {:ok, %{status: s, body: b}} -> {:error, {:route, s, b}}
        {:error, e} -> {:error, e}
      end
    else
      {:error, e} -> {:error, {:classify, e}}
    end
  end

  defp route_body(input, opts) do
    case Keyword.fetch(opts, :classify) do
      {:ok, classify} ->
        with {:ok, c} <- classify.(input), do: {:ok, classification_body(c)}

      :error ->
        with {:ok, raw} <- Keyword.get(opts, :raw_page, &GlamScribe.PageRouter.raw_page/1).(input),
             do: {:ok, %{task: "route", raw: raw}}
    end
  end

  defp classification_body(c),
    do: %{
      task: "route",
      classification:
        Map.take(
          c,
          ~w(scripts material material_p material_probs layout has_text rotate rotate_source table_kind)
        )
    }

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

      {:rate_limited, secs} when once ->
        {:error, {:rate_limited, secs}}

      {:rate_limited, secs} ->
        Logger.warning("volunteer: lease limit reached, waiting #{secs} s")
        sleep(opts, secs * 1000)
        loop(opts, max, done, idle_ms)

      {:error, e} when once ->
        {:error, e}

      other ->
        if other != :no_work, do: Logger.warning("volunteer: #{inspect(other)}")
        sleep(opts, idle_ms)
        loop(opts, max, done, idle_ms)
    end
  end

  defp sleep(opts, ms), do: Keyword.get(opts, :sleep, &Process.sleep/1).(ms)

  defp req(opts) do
    # tests point :req_options at the Phoenix endpoint in-process
    GlamScribe.HTTP.new(
      [
        base_url: Keyword.fetch!(opts, :server),
        auth: {:bearer, Keyword.fetch!(opts, :token)},
        receive_timeout: 60_000,
        retry: &retry?/2
      ],
      Keyword.get(opts, :req_options, [])
    )
  end

  defp lease(opts) do
    pipelines = opts[:pipelines] || Models.hostable_pipelines()
    body = %{pipelines: pipelines, tasks: ["route", "ocr"]}
    body = if id = opts[:item_id], do: Map.put(body, :item_id, id), else: body

    body =
      case opts[:institutions] do
        [_ | _] = domains -> Map.put(body, :institutions, domains)
        _ -> body
      end

    case Req.post(req(opts), url: "/api/v1/leases", json: body) do
      {:ok, %{status: 200, body: unit}} -> {:ok, unit}
      {:ok, %{status: 204}} -> :no_work
      {:ok, %{status: 429} = resp} -> {:rate_limited, retry_after(resp)}
      {:ok, %{status: s, body: b}} -> {:error, {:lease, s, b}}
      {:error, e} -> {:error, e}
    end
  end

  @doc false
  # Req's transient retries (any method), except 429s, which we handle:
  # their Retry-After can be long (a lease limit is hourly).
  def retry?(_request, %Req.Response{status: s}), do: s in [408, 500, 502, 503, 504]

  def retry?(_request, %Req.TransportError{reason: r}),
    do: r in [:timeout, :econnrefused, :closed]

  def retry?(_request, _exception), do: false

  # seconds from a 429's Retry-After (60 if it's missing or not a number)
  defp retry_after(resp) do
    with [value | _] <- Req.Response.get_header(resp, "retry-after"),
         {secs, ""} when secs > 0 <- Integer.parse(value) do
      secs
    else
      _ -> 60
    end
  end

  # a POST that waits out one 429 (Retry-After) and tries again
  defp post(opts, url, body) do
    case Req.post(req(opts), url: url, json: body) do
      {:ok, %{status: 429} = resp} ->
        sleep(opts, retry_after(resp) * 1000)
        Req.post(req(opts), url: url, json: body)

      other ->
        other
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
          list when is_list(list) -> GlamScribe.Scripts.parse(list)
          _ -> nil
        end
    }
  end

  defp process(%{"route" => %{"pipeline" => p} = route} = unit, opts) when is_binary(p) do
    # exactly the routed pipeline, in this machine's runtime (MLX or GGUF)
    route = %{route | "pipeline" => Models.for_runtime(p)}
    fun = Keyword.get(opts, :process_route, &PageProcessor.process_route/2)

    case fun.(page_input(unit), route) do
      {:ok, r} -> {:ok, Map.put(r, :pipeline, p)}
      {:error, e} -> {:error, {:process, e}}
    end
  end

  defp process(_unit, _opts), do: {:error, :unrouted_unit}

  @doc """
  Make sure this machine has the page models we don't ship in the repo (the
  layout ONNX), downloading them from Hugging Face at the revision and
  SHA-256 pinned in `native/llama/weights.json` if missing. Returns `:ok` or
  `{:error, reason}`.
  """
  def ensure_models(opts) do
    path = GlamScribe.LayoutModel.path()

    if File.exists?(path) do
      :ok
    else
      File.mkdir_p!(Path.dirname(path))
      Logger.info("volunteer: downloading the layout model from Hugging Face")

      entry =
        Keyword.get_lazy(opts, :layout_entry, fn -> Weights.entry("pp_doclayout_v3.onnx") end)

      case Weights.download_to(path, entry, req_options: Keyword.get(opts, :req_options, [])) do
        :ok -> :ok
        {:error, {:http, s}} -> {:error, {:layout_model, s}}
        {:error, :checksum_mismatch} -> {:error, {:layout_model, :checksum_mismatch}}
        {:error, e} -> {:error, e}
      end
    end
  end

  defp submit(unit, r, opts) do
    body = %{
      text: r.text,
      regions: GlamScribe.Evals.json_safe(r.regions),
      pipeline: r.pipeline,
      provenance: provenance(r)
    }

    case post(opts, "/api/v1/leases/#{unit["page_id"]}", body) do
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
      "client" => "glam_scribe/#{Application.spec(:glam_scribe, :vsn)}",
      "models" =>
        Enum.map(models, fn name ->
          spec = Map.get(Models.all(), name, %{})
          %{"name" => name, "backend" => to_string(spec[:backend]), "weights" => spec[:model]}
        end),
      "route" => GlamScribe.Evals.json_safe(r[:route]),
      "layout_model" => r[:layout_model],
      "elapsed_ms" => r[:elapsed_ms],
      "tiers_used" => GlamScribe.Evals.json_safe(r[:tiers_used]),
      "flagged" => r[:flagged]
    }
  end
end
