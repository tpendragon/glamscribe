defmodule OcrRunner.IIIF.ManifestCache do
  @moduledoc """
  An in-memory TTL cache of source IIIF manifests (decoded JSON), so the
  forked manifest (`OcrRunner.IIIF.Fork`) doesn't hit Figgy on every
  request.

  Entries live for `:manifest_cache_ttl_ms` (app env, default one hour).
  When a refresh fails, the stale copy is served rather than an error.
  Failures are never cached. The table is a public ETS set owned by this
  process; reads don't go through the GenServer.
  """
  use GenServer

  alias OcrRunner.IIIF

  @table __MODULE__
  @default_ttl :timer.hours(1)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  The decoded manifest at `url`, from the cache while fresh, otherwise
  fetched with `fetcher` (default `OcrRunner.IIIF.fetch_json/1`).
  """
  def fetch(url, fetcher \\ &IIIF.fetch_json/1) do
    now = System.monotonic_time(:millisecond)
    ttl = ttl()

    case lookup(url) do
      {json, at} when now - at < ttl ->
        {:ok, json}

      stale ->
        case fetcher.(url) do
          {:ok, json} when is_map(json) ->
            :ets.insert(@table, {url, json, now})
            {:ok, json}

          {:ok, _} ->
            fallback(stale, {:error, :not_a_manifest})

          {:error, _} = err ->
            fallback(stale, err)
        end
    end
  end

  defp fallback({json, _at}, _err), do: {:ok, json}
  defp fallback(nil, err), do: err

  defp lookup(url) do
    case :ets.lookup(@table, url) do
      [{^url, json, at}] -> {json, at}
      [] -> nil
    end
  end

  @doc "Drop every entry (tests, or after a source changes)."
  def clear, do: :ets.delete_all_objects(@table)

  defp ttl, do: Application.get_env(:ocr_runner, :manifest_cache_ttl_ms, @default_ttl)
end
