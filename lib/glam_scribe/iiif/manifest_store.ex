defmodule GlamScribe.IIIF.ManifestStore do
  @moduledoc """
  Source IIIF manifests, stored in Postgres (`item_manifests`,
  `GlamScribe.IIIF.ItemManifest`) so the forked manifest
  (`GlamScribe.IIIF.Fork`) is built without asking Figgy.

    * **Ingest** (`GlamScribe.Library.ingest/2`) already fetches each
      manifest; it stores the response body here (`put/2`).
    * **Items ingested before this table existed** get their manifest
      fetched once, on first use (`source_json/1`), and stored. That fetch is
      single-flight per URL: concurrent requests wait for the one fetch in
      progress instead of starting their own. Failures are remembered for
      `:manifest_negative_ttl_ms` (default 5 minutes), during which requests
      get the error straight away, so public traffic can't hammer Figgy.
    * **Refresh** happens only on purpose: an admin re-ingesting or
      reprocessing an item (`GlamScribe.Workers.RefreshManifest`) or
      `mix ocr.refresh_manifest`, with a conditional GET (`refresh/1`).

  Fetches are bounded (`GlamScribe.IIIF.fetch_document/2`: 20 MB, short
  timeouts, one retry).

  The process only coordinates fetches (who fetches a URL, who waits) and
  owns the negative-cache table; the fetch and the database write run in
  the requesting process.
  """
  use GenServer

  import Ecto.Query

  alias GlamScribe.{IIIF, Repo}
  alias GlamScribe.IIIF.ItemManifest
  alias GlamScribe.Library.Item

  require Logger

  @negative __MODULE__.Negative
  @default_negative_ttl :timer.minutes(5)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # ---- storage ---------------------------------------------------------------------

  @doc """
  Store a fetched document (`GlamScribe.IIIF.fetch_document/2`'s map) as
  `item_id`'s source manifest, replacing any earlier one.
  """
  def put(item_id, %{url: url, body: body} = doc) when is_binary(body) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    row = %ItemManifest{
      item_id: item_id,
      source_url: url,
      body_gz: :zlib.gzip(body),
      sha256: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower),
      byte_size: byte_size(body),
      etag: doc[:etag],
      last_modified: doc[:last_modified],
      fetched_at: now
    }

    result =
      Repo.insert(row,
        on_conflict:
          {:replace,
           [
             :source_url,
             :body_gz,
             :sha256,
             :byte_size,
             :etag,
             :last_modified,
             :fetched_at,
             :updated_at
           ]},
        conflict_target: :item_id
      )

    forget_failure(url)

    # who holds it and where it lives, as this version of the manifest says
    with {:ok, _} <- result,
         %{} = json <- doc[:json] || decode_body(body),
         do: GlamScribe.IIIF.Attribution.update_item(item_id, json)

    result
  end

  defp decode_body(body) do
    case Jason.decode(body) do
      {:ok, %{} = json} -> json
      _ -> nil
    end
  end

  @doc "An item's stored manifest row, or nil."
  def get(item_id), do: Repo.get(ItemManifest, item_id)

  @doc """
  The version of an item's stored manifest (its SHA-256), without loading
  the body, or nil when none is stored. For cache keys.
  """
  def version(item_id) do
    Repo.one(from m in ItemManifest, where: m.item_id == ^item_id, select: m.sha256)
  end

  @doc "The decoded JSON of a stored manifest."
  def decode(%ItemManifest{body_gz: gz}), do: gz |> :zlib.gunzip() |> Jason.decode!()

  # ---- reading, fetching once if needed -------------------------------------------

  @doc """
  The source manifest (decoded JSON) of `item`: from the database, or — for
  an item without a stored manifest — fetched once (single-flight) and
  stored. `{:ok, json}` or `{:error, reason}` (also while a recent failure
  is remembered).
  """
  def source_json(%Item{} = item) do
    case get(item.id) do
      %ItemManifest{} = m -> {:ok, decode(m)}
      nil -> fetch_once(item)
    end
  end

  defp fetch_once(%Item{id: id, manifest_url: url}) do
    case GenServer.call(__MODULE__, {:claim, url}, wait_ms()) do
      {:failed, reason} ->
        {:error, reason}

      {:result, result} ->
        result

      :leader ->
        result =
          try do
            lead(id, url)
          catch
            kind, e -> {:error, {kind, e}}
          end

        GenServer.call(__MODULE__, {:done, url, result})
        result
    end
  end

  defp lead(id, url) do
    # a fetch that finished just before we claimed may already have stored it
    case get(id) do
      %ItemManifest{} = m ->
        {:ok, decode(m)}

      nil ->
        case IIIF.fetch_document(url) do
          {:ok, doc} ->
            {:ok, _} = put(id, doc)
            {:ok, doc.json}

          :not_modified ->
            {:error, :unexpected_not_modified}

          {:error, reason} ->
            Logger.warning("source manifest #{url} for #{id}: #{inspect(reason)}")
            {:error, reason}
        end
    end
  end

  # a waiter waits at most for the leader's whole fetch
  defp wait_ms, do: 60_000

  @doc """
  Re-fetch `item`'s manifest (an admin action): a conditional GET with the
  stored validators. `{:ok, :not_modified}` (only `fetched_at` is touched),
  `{:ok, :updated}`, `{:ok, :stored}` (there was none) or `{:error, reason}`.
  Clears a remembered failure for the URL.
  """
  def refresh(%Item{id: id, manifest_url: url}) do
    forget_failure(url)
    stored = get(id)

    opts =
      case stored do
        %ItemManifest{source_url: ^url} = m -> [etag: m.etag, last_modified: m.last_modified]
        _ -> []
      end

    case IIIF.fetch_document(url, opts) do
      :not_modified ->
        stored
        |> Ecto.Changeset.change(fetched_at: DateTime.utc_now() |> DateTime.truncate(:second))
        |> Repo.update!()

        {:ok, :not_modified}

      {:ok, doc} ->
        {:ok, _} = put(id, doc)
        {:ok, if(stored, do: :updated, else: :stored)}

      {:error, _} = err ->
        err
    end
  end

  # ---- negative cache -----------------------------------------------------------

  @doc "Drop a remembered fetch failure for `url`."
  def forget_failure(url) do
    # CLI tasks store manifests without the app (and so this table) running
    if :ets.whereis(@negative) != :undefined, do: :ets.delete(@negative, url)
    :ok
  end

  # test helper: resets the negative cache between tests
  @doc false
  def clear_failures, do: :ets.delete_all_objects(@negative)

  defp negative_ttl,
    do: Application.get_env(:glam_scribe, :manifest_negative_ttl_ms, @default_negative_ttl)

  # ---- server --------------------------------------------------------------------

  @impl true
  def init(nil) do
    :ets.new(@negative, [:named_table, :public, :set, read_concurrency: true])
    # url => %{leader: monitor_ref, waiters: [from]}
    {:ok, %{inflight: %{}}}
  end

  @impl true
  def handle_call({:claim, url}, {pid, _} = from, state) do
    now = System.monotonic_time(:millisecond)
    negative_ttl = negative_ttl()

    case {:ets.lookup(@negative, url), state.inflight} do
      {[{^url, reason, at}], _} when now - at < negative_ttl ->
        {:reply, {:failed, reason}, state}

      {_, %{^url => flight}} ->
        flight = %{flight | waiters: [from | flight.waiters]}
        {:noreply, put_in(state.inflight[url], flight)}

      _ ->
        ref = Process.monitor(pid)
        {:reply, :leader, put_in(state.inflight[url], %{leader: ref, waiters: []})}
    end
  end

  def handle_call({:done, url, result}, _from, state) do
    case result do
      {:error, reason} ->
        :ets.insert(@negative, {url, reason, System.monotonic_time(:millisecond)})

      _ ->
        :ok
    end

    {:reply, :ok, finish(state, url, result)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.inflight, fn {_url, f} -> f.leader == ref end) do
      {url, _} -> {:noreply, finish(state, url, {:error, :fetch_aborted})}
      nil -> {:noreply, state}
    end
  end

  defp finish(state, url, result) do
    case Map.pop(state.inflight, url) do
      {nil, _} ->
        state

      {flight, inflight} ->
        Process.demonitor(flight.leader, [:flush])
        Enum.each(flight.waiters, &GenServer.reply(&1, {:result, result}))
        %{state | inflight: inflight}
    end
  end
end
