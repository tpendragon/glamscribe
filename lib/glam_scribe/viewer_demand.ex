defmodule GlamScribe.ViewerDemand do
  @moduledoc """
  A viewer on some library's website asked for our annotations on a manifest
  we haven't read (`GET /iiif/annotations?canvas=`, `/iiif/transcription?manifest=`):
  ask for it to be read, as if someone had used `/request`.

  The request goes through `GlamScribe.ManifestRequests.create/2` with every
  check the form has (https, a public website, collections expanded). A
  manifest from an approved institution goes straight to the queue; one from
  an institution we haven't approved waits for an admin, and nothing is
  fetched from it. Its note says which website's viewer asked. The limit
  is per website (`:viewer_per_origin_per_hour`), not per reader, so a
  reader paging through several books doesn't run into the form's limit.

  It's on the path of every page turn in an unread book, so it's cheap:

    * `note/2` returns at once; the work runs in a task after the response.
    * A manifest noted in the last `:ttl_ms` (default an hour) on this
      machine is skipped without touching the database (an ETS table, at
      most `:max_entries`, default 50,000, then started afresh).
    * Otherwise one lookup: a manifest we have as an item (any spelling),
      or that anyone has already asked for (waiting, failed or rejected), is
      left alone; requests never re-offer an existing item's pages.

  `config :glam_scribe, GlamScribe.ViewerDemand, async: false` (tests) runs
  the work in the caller.
  """
  use GenServer
  require Logger

  alias GlamScribe.{ManifestLookup, ManifestRequests}

  @table __MODULE__

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  defp config, do: Application.get_env(:glam_scribe, __MODULE__, [])
  defp ttl_ms, do: Keyword.get(config(), :ttl_ms, 3_600_000)
  defp max_entries, do: Keyword.get(config(), :max_entries, 50_000)

  @doc """
  A viewer on `origin` (`"https://dpul.princeton.edu"`) wants the OCR of
  the manifest at `url` (already `ManifestLookup.parse/1`d). Always `:ok`.
  """
  def note(url, origin) when is_binary(url) and is_binary(origin) do
    if first_in_a_while?(url) do
      if Keyword.get(config(), :async, true),
        do:
          Task.Supervisor.start_child(GlamScribe.TaskSupervisor, fn -> request(url, origin) end),
        else: request(url, origin)
    end

    :ok
  end

  @doc """
  The manifest a source canvas id belongs to, where its form says: Figgy's
  canvases are `<manifest>/canvas/<id>`. nil for anyone else's, whose
  canvas ids don't name their manifest (a reference should then say it,
  `&manifest=`).

      iex> GlamScribe.ViewerDemand.manifest_for_canvas(
      ...>   "https://figgy.princeton.edu/concern/scanned_resources/0b6a2f0e-1111-4c2a-9a3e-5d6f7a8b9c0d/manifest/canvas/f1fc75cd"
      ...> )
      "https://figgy.princeton.edu/concern/scanned_resources/0b6a2f0e-1111-4c2a-9a3e-5d6f7a8b9c0d/manifest"

      iex> GlamScribe.ViewerDemand.manifest_for_canvas("https://collections.library.yale.edu/manifests/oid/1/canvas/2")
      nil
  """
  def manifest_for_canvas(canvas_id) do
    case Regex.run(
           ~r"^(https://figgy\.princeton\.edu/concern/[a-z_]+/[0-9a-f-]{36}/manifest)/canvas/[^/]+$",
           canvas_id
         ) do
      [_, manifest] -> manifest
      _ -> nil
    end
  end

  @doc "Forget what was noted (tests)."
  def clear, do: :ets.delete_all_objects(@table)

  # ---- internals -------------------------------------------------------------

  defp first_in_a_while?(url) do
    now = System.monotonic_time(:millisecond)

    if :ets.info(@table, :size) >= max_entries(), do: clear()

    ttl = ttl_ms()

    case :ets.lookup(@table, url) do
      [{^url, at}] when now - at < ttl -> false
      _ -> :ets.insert(@table, {url, now})
    end
  end

  defp request(url, origin) do
    cond do
      ManifestLookup.find_item(url, GlamScribeWeb.Endpoint.url()) ->
        :known

      ManifestLookup.latest_request(url) ->
        :requested

      true ->
        attrs = %{"url" => url, "note" => "Asked for automatically: a viewer on #{origin}."}

        case ManifestRequests.create(attrs, ip: "viewer:" <> origin, viewer: origin) do
          {:ok, req} ->
            Logger.info("viewer on #{origin} requested #{url} (#{req.status})")
            {:ok, req}

          {:error, {:rate_limited, _}} ->
            # that site's limit, not the manifest's: another site may ask
            :ets.delete(@table, url)
            :rate_limited

          {:error, reason} ->
            Logger.debug("viewer request for #{url} from #{origin} not made: #{inspect(reason)}")
            :refused
        end
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, nil}
  end
end
