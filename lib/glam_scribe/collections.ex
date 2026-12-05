defmodule GlamScribe.Collections do
  @moduledoc """
  Queue whole collections from digital-collections.princeton.edu for OCR.

      Collections.queue("https://digital-collections.princeton.edu/collections/ethiopic_manuscripts")
      # => records the collection and enqueues an
      #    GlamScribe.Workers.IngestCollection job

  The job pages through the collection's search results (`run/2`), one
  page of item ids per batch: items already in the library are linked to
  the collection and skipped, new ones go through `GlamScribe.Library.ingest/2`
  (so their pages are offered to volunteers like any other item). After
  each batch the collection's `next_page` and counters are saved, so a
  retried or continued job resumes where the last one stopped. Progress is
  broadcast as `{:collection_updated, %Collection{}}` on `subscribe/0`.

  Queueing a collection that already finished starts a fresh run from the
  first page (picking up items added since); queueing one that is still
  queued, running or failed resumes it.

  Config (`config :glam_scribe, GlamScribe.Collections`): `:pages_per_job`
  (search pages per job before it hands over to a continuation job,
  default 10) and `:item_delay_ms` (pause between manifest fetches,
  default 250).
  """

  import Ecto.Query

  alias GlamScribe.{DigitalCollections, Library, Repo}
  alias GlamScribe.Library.{Collection, CollectionItem, Item}
  alias GlamScribe.Workers.IngestCollection

  require Logger

  @topic "collections"

  def subscribe, do: Phoenix.PubSub.subscribe(GlamScribe.PubSub, @topic)

  def broadcast(%Collection{} = c) do
    Phoenix.PubSub.broadcast(GlamScribe.PubSub, @topic, {:collection_updated, c})
    c
  end

  defp config(key, default),
    do: Application.get_env(:glam_scribe, __MODULE__, []) |> Keyword.get(key, default)

  # ---- queueing ---------------------------------------------------------------

  @doc """
  Resolve `input` (a collection URL or slug) and queue it. Returns
  `{:ok, collection}` or `{:error, reason}` (see
  `GlamScribe.DigitalCollections.resolve/1`; also `:empty` for a collection
  without items).
  """
  def queue(input) when is_binary(input) do
    with {:ok, resolved} <- DigitalCollections.resolve(input), do: queue_resolved(resolved)
  end

  @doc "Queue an already resolved collection (`DigitalCollections.resolve/1`'s map)."
  def queue_resolved(resolved) do
    Repo.transaction(fn ->
      case record(resolved) do
        {:ok, c} ->
          %{collection_id: c.id} |> IngestCollection.new() |> Oban.insert!()
          c

        {:error, e} ->
          Repo.rollback(e)
      end
    end)
    |> case do
      {:ok, c} -> {:ok, broadcast(c)}
      err -> err
    end
  end

  @doc """
  Create or update the collection row for a resolved collection, without
  enqueueing a job (`mix ocr.ingest_collection` then calls `run/2` itself).
  A finished collection is reset for a fresh run; any other keeps its
  progress so it resumes.
  """
  def record(%{item_count: 0}), do: {:error, :empty}

  def record(%{slug: slug} = resolved) do
    attrs = Map.take(resolved, [:slug, :title, :source_url, :filter, :item_count])

    case Repo.one(from c in Collection, where: c.slug == ^slug, lock: "FOR UPDATE") do
      nil ->
        %Collection{} |> Collection.changeset(attrs) |> Repo.insert()

      %Collection{status: "done"} = c ->
        c
        |> Collection.changeset(
          Map.merge(attrs, %{
            status: "queued",
            next_page: 1,
            ingested_count: 0,
            skipped_count: 0,
            failed_count: 0,
            error: nil,
            completed_at: nil
          })
        )
        |> Repo.update()

      c ->
        c |> Collection.changeset(Map.put(attrs, :error, nil)) |> Repo.update()
    end
  end

  # ---- queries ----------------------------------------------------------------

  @doc "All collections, newest first (admin view)."
  def list do
    Repo.all(from c in Collection, order_by: [desc: c.inserted_at, desc: c.id])
  end

  def count, do: Repo.aggregate(Collection, :count)

  def get_by_slug(slug), do: Repo.get_by(Collection, slug: slug)

  # ---- the work loop ----------------------------------------------------------

  @doc """
  Process up to `:max_pages` search pages (default `:pages_per_job`) of a
  collection, starting at its `next_page`. Returns `{:done, collection}`,
  `{:more, collection}` (call again to continue) or
  `{:error, reason, collection}` (the failed page is retried next time).
  """
  def run(%Collection{} = c, opts \\ []) do
    max_pages = Keyword.get(opts, :max_pages, config(:pages_per_job, 10))
    per_page = Keyword.get(opts, :per_page, DigitalCollections.per_page())

    c = c |> update!(%{status: "running", error: nil}) |> broadcast()
    run_pages(c, max_pages, per_page)
  end

  defp run_pages(c, 0, _per_page), do: {:more, c}

  defp run_pages(c, left, per_page) do
    case DigitalCollections.fetch_page(c, c.next_page, per_page) do
      {:ok, %{ids: []} = res} ->
        {:done, finish(c, res.total)}

      {:ok, %{ids: ids, total: total}} ->
        {ingested, skipped, failed} = ingest_batch(c, ids)

        c =
          c
          |> update!(%{
            next_page: c.next_page + 1,
            item_count: if(total > 0, do: total, else: c.item_count),
            ingested_count: c.ingested_count + ingested,
            skipped_count: c.skipped_count + skipped,
            failed_count: c.failed_count + failed
          })
          |> broadcast()

        if length(ids) < per_page,
          do: {:done, finish(c, total)},
          else: run_pages(c, left - 1, per_page)

      {:error, reason} ->
        msg = "search page #{c.next_page}: #{error_message(reason)}"
        Logger.warning("collection #{c.slug}: #{msg}")
        {:error, reason, c |> update!(%{status: "error", error: msg}) |> broadcast()}
    end
  end

  defp finish(c, total) do
    c =
      c
      |> update!(%{
        status: "done",
        item_count: if(total > 0, do: total, else: c.item_count),
        completed_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> broadcast()

    # the bulk download picks up the new items now, not after the debounce
    GlamScribe.CollectionExports.request_now(c.id)
    c
  end

  @doc """
  Ingest one batch of item ids into a collection. Items already in the
  library are only linked. Returns `{ingested, skipped, failed}`.
  """
  def ingest_batch(%Collection{} = c, ids) do
    present = MapSet.new(Repo.all(from i in Item, where: i.id in ^ids, select: i.id))
    {old, new} = Enum.split_with(ids, &MapSet.member?(present, &1))
    link(c, old)

    delay = config(:item_delay_ms, 250)

    {ingested, failed} =
      new
      |> Enum.with_index()
      |> Enum.reduce({0, 0}, fn {id, i}, {ok, bad} ->
        if i > 0 and delay > 0, do: Process.sleep(delay)

        case ingest_item(id) do
          # a multi-volume work: every volume joins the collection
          {:ok, items} ->
            link(c, Enum.map(items, & &1.id))
            {ok + length(items), bad}

          {:error, reason} ->
            msg = if reason == :not_found, do: "no manifest", else: error_message(reason)
            Logger.warning("collection #{c.slug}: item #{id} failed: #{msg}")
            {ok, bad + 1}
        end
      end)

    {ingested, length(old), failed}
  end

  defp ingest_item(id) do
    Library.ingest_all(id)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp link(_c, []), do: :ok

  defp link(c, item_ids) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    rows = for id <- item_ids, do: %{collection_id: c.id, item_id: id, inserted_at: now}
    Repo.insert_all(CollectionItem, rows, on_conflict: :nothing)
    :ok
  end

  defp update!(c, attrs), do: c |> Collection.changeset(attrs) |> Repo.update!()

  # ---- requested IIIF collections ----------------------------------------------

  @doc """
  The library collection for a requested IIIF Collection at `url`
  (`GlamScribe.ManifestRequests`), created the first time (kind `"iiif"`,
  a slug from its `title` and URL), its title brought up to date after.
  """
  def for_iiif(url, title) do
    title = if title in [nil, ""], do: url, else: title

    case Repo.get_by(Collection, kind: "iiif", source_url: url) do
      nil ->
        %Collection{kind: "iiif", status: "running"}
        |> Collection.changeset(%{slug: iiif_slug(url, title), title: title, source_url: url})
        |> Repo.insert!()

      %Collection{title: ^title} = c ->
        c

      c ->
        update!(c, %{title: title})
    end
  end

  @doc """
  A slug for a requested collection: its title's words, and a few hex
  digits of its URL so two collections of one title differ.

      iex> GlamScribe.Collections.iiif_slug("https://x.org/c", "Archives -- SLU Yearbooks")
      "archives-slu-yearbooks-d22dc3"
  """
  def iiif_slug(url, title) do
    words =
      title
      |> String.downcase()
      |> String.replace(~r/[^\p{L}\p{N}]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, 60)
      |> String.trim("-")

    hash = :crypto.hash(:sha, url) |> Base.encode16(case: :lower) |> binary_part(0, 6)
    if words == "", do: "collection-" <> hash, else: words <> "-" <> hash
  end

  @doc "Put items in a collection (once each)."
  def add_items(%Collection{} = c, item_ids), do: link(c, item_ids)

  @doc """
  Bring a requested collection's counters and status up to date from its
  members' requests (not those that are collections themselves):
  `item_count` all of them, `ingested_count` those in the library,
  `failed_count` those that
  failed or were turned down; `"running"` while any wait, else `"done"`.
  """
  def tally(%Collection{kind: "iiif", id: id} = c) do
    counts =
      from(r in GlamScribe.Library.ManifestRequest,
        join: p in GlamScribe.Library.ManifestRequest,
        on: p.id == r.parent_id,
        where: p.collection_id == ^id,
        group_by: r.status,
        select: {r.status, count()}
      )
      |> Repo.all()
      |> Map.new()

    n = fn statuses -> statuses |> Enum.map(&Map.get(counts, &1, 0)) |> Enum.sum() end
    waiting = n.(["pending"])

    c
    |> update!(%{
      item_count: n.(Map.keys(counts) -- ["collection"]),
      ingested_count: n.(["queued"]),
      failed_count: n.(["failed", "rejected"]),
      status: if(waiting > 0, do: "running", else: "done"),
      completed_at:
        if(waiting > 0,
          do: nil,
          else: c.completed_at || DateTime.utc_now() |> DateTime.truncate(:second)
        )
    })
    |> broadcast()
  end

  @doc "A short human-readable message for an error reason."
  def error_message(:not_found), do: "collection not found"
  def error_message(:empty), do: "collection has no items"
  def error_message(:blank), do: "enter a collection URL or slug"
  def error_message(:invalid_input), do: "not a collection URL or slug"
  def error_message(:unsupported_host), do: "only digital-collections.princeton.edu is supported"
  def error_message({:http, status}), do: "HTTP #{status}"
  def error_message(%{__exception__: true} = e), do: Exception.message(e)
  def error_message(msg) when is_binary(msg), do: msg
  def error_message(other), do: inspect(other)
end
