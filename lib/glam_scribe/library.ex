defmodule GlamScribe.Library do
  @moduledoc """
  Items (IIIF manifests) and their pages.

      Library.ingest("https://digital-collections.princeton.edu/i/.../item/<uuid>")
      # => fetches manifest, creates item + pages, offers the pages to volunteers
  """

  import Ecto.Query
  alias GlamScribe.{IIIF, Institutions, Repo, Router}
  alias GlamScribe.Library.{Collection, CollectionItem, Item, Page}

  @topic "library"
  def subscribe, do: Phoenix.PubSub.subscribe(GlamScribe.PubSub, @topic)

  def subscribe(item_id),
    do: Phoenix.PubSub.subscribe(GlamScribe.PubSub, @topic <> ":" <> item_id)

  def broadcast(item_id, msg) do
    Phoenix.PubSub.broadcast(GlamScribe.PubSub, @topic, msg)
    Phoenix.PubSub.broadcast(GlamScribe.PubSub, @topic <> ":" <> item_id, msg)
  end

  @doc """
  Ingest an item and offer its pages to volunteers (`dispatch/3`).

  The fetched source manifest is stored (`GlamScribe.IIIF.ManifestStore`),
  replacing an earlier copy: re-ingesting is how an admin refreshes it.

  Options: `:pipeline` (default `"auto"`: each page is routed when a
  volunteer leases it), `:pages` (a range/list of canvas indexes to limit
  processing), `:replication` (independent readings per page, default 1),
  `:enqueue` (default true; false only creates the item and pages).

  The item belongs to its manifest host's institution
  (`GlamScribe.Institutions`): ingesting is an admin's (or an admin task's)
  decision, so that institution is approved if it wasn't already
  (`Institutions.ensure_approved/2`; `:approved_by`, default
  `"admin ingest"`). `:institution` gives the institution instead.
  """
  def ingest(input, opts \\ []) do
    with {:ok, m} <- IIIF.resolve(input), do: ingest_manifest(m, opts)
  end

  @doc """
  `ingest/2` for any input, multi-volume works included: `{:ok, items}`.

  A multi-volume work (a IIIF Collection, `GlamScribe.IIIF.fetch_manifest/2`)
  is ingested volume by volume, each labelled with the work's title
  (`volume_label/2`): a volume's own label is often just "Copy 4" or
  "Vol. 2". Volumes already in the library keep their pages and progress;
  only their label is brought in line.
  """
  def ingest_all(input, opts \\ []) do
    case IIIF.resolve(input) do
      {:ok, m} ->
        with {:ok, item} <- ingest_manifest(m, opts), do: {:ok, [item]}

      {:error, {:multi_volume, %{volumes: []}}} ->
        {:error, "that is a collection of collections: request it on /request instead"}

      {:error, {:multi_volume, %{label: work, volumes: urls}}} ->
        ingest_volumes(work, urls, opts)

      error ->
        error
    end
  end

  defp ingest_volumes(work, urls, opts) do
    Enum.reduce_while(urls, {:ok, []}, fn url, {:ok, items} ->
      case volume(work, url, opts) do
        {:ok, item} -> {:cont, {:ok, items ++ [item]}}
        {:error, reason} -> {:halt, {:error, {:volume, url, reason}}}
      end
    end)
  end

  defp volume(work, url, opts) do
    case Repo.get(Item, IIIF.item_id(url)) do
      %Item{} = item ->
        label = volume_label(item.label, work)

        if label == item.label do
          {:ok, item}
        else
          {:ok, item} = item |> Ecto.Changeset.change(label: label) |> Repo.update()
          broadcast(item.id, {:item_updated, item.id})
          {:ok, item}
        end

      nil ->
        with {:ok, m} <- IIIF.fetch_manifest(url),
             do: ingest_manifest(%{m | label: volume_label(m.label, work)}, opts)
    end
  end

  @doc """
  A volume's label with its work's title in front ("Streets in the moon /
  by Archibald MacLeish. — Copy 4"), unless it already starts with it.
  """
  def volume_label(label, work) when work in [nil, ""], do: label
  def volume_label(label, work) when label in [nil, ""], do: work

  def volume_label(label, work) do
    if String.starts_with?(label, work), do: label, else: "#{work} — #{label}"
  end

  @doc """
  Delete an item and everything about it: its pages and their readings,
  its stored source manifest and its collection memberships (the database
  cascades). A manifest request that led to it is kept, unlinked. The
  collections it was in re-export without it (debounced,
  `GlamScribe.CollectionExports`). `{:ok, item}` or `{:error, :not_found}`.
  """
  def delete_item(id) do
    case Repo.get(Item, id) do
      nil ->
        {:error, :not_found}

      item ->
        collections =
          Repo.all(from ci in CollectionItem, where: ci.item_id == ^id, select: ci.collection_id)

        {:ok, item} = Repo.delete(item)

        for c <- collections,
            do:
              GlamScribe.CollectionExports.schedule(c, GlamScribe.CollectionExports.debounce_s())

        broadcast(id, {:item_deleted, id})
        {:ok, item}
    end
  end

  @doc "`ingest/2` for a manifest already fetched and parsed (`GlamScribe.IIIF.fetch_manifest/2`)."
  def ingest_manifest(m, opts \\ []) do
    url = m.manifest_url

    route = Router.route_item(m)
    pipeline = Keyword.get(opts, :pipeline) || route.pipeline

    institution =
      Keyword.get_lazy(opts, :institution, fn ->
        url
        |> Institutions.domain_for_url()
        |> Institutions.ensure_approved(Keyword.get(opts, :approved_by, "admin ingest"))
      end)

    institution_id = institution && institution.id

    {:ok, item} =
      %Item{institution_id: institution_id}
      |> Item.changeset(%{
        id: m.id,
        label: m.label,
        manifest_url: url,
        metadata: m.metadata,
        viewing_direction: m.viewing_direction,
        pipeline: pipeline,
        status: "queued",
        page_count: length(m.canvases),
        route: Map.new(route, fn {k, v} -> {to_string(k), json(v)} end)
      })
      |> Repo.insert(
        on_conflict:
          {:replace,
           [
             :label,
             :metadata,
             :pipeline,
             :status,
             :page_count,
             :route,
             :institution_id,
             :updated_at
           ]},
        conflict_target: :id
      )

    # the source manifest, so public requests never refetch it from Figgy
    if source = m[:source], do: {:ok, _} = IIIF.ManifestStore.put(item.id, source)

    selected =
      case Keyword.get(opts, :pages) do
        nil -> m.canvases
        sel -> Enum.filter(m.canvases, &(&1.index in sel))
      end

    pages =
      for c <- m.canvases do
        {:ok, p} =
          %Page{}
          |> Page.changeset(%{
            item_id: item.id,
            canvas_index: c.index,
            canvas_id: c.canvas_id,
            label: c.label,
            image_service: c.image_service,
            width: c.width,
            height: c.height
          })
          |> Repo.insert(
            on_conflict:
              {:replace, [:canvas_id, :label, :image_service, :width, :height, :updated_at]},
            conflict_target: [:item_id, :canvas_index],
            returning: true
          )

        p
      end

    if Keyword.get(opts, :enqueue, true) do
      sel_idx = MapSet.new(selected, & &1.index)

      Enum.filter(pages, &(&1.canvas_index in sel_idx))
      |> then(&dispatch(item, &1, Keyword.get(opts, :replication, 1)))
    end

    broadcast(item.id, {:item_updated, item.id})
    {:ok, item}
  end

  defp json(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: to_string(v)
  defp json(v) when is_list(v), do: Enum.map(v, &json/1)
  defp json(v), do: v

  # every page is read by volunteers (browsers, and command-line workers via
  # `mix ocr.volunteer`): offered at `/contribute`
  defp dispatch(item, pages, replication),
    do: GlamScribe.Volunteer.offer_item(item.id, replication, Enum.map(pages, & &1.canvas_index))

  def reprocess_item(item_id, pipeline) do
    Repo.get!(Item, item_id)
    |> Item.changeset(%{pipeline: pipeline, status: "queued"})
    |> Repo.update!()

    GlamScribe.Workers.RefreshManifest.enqueue(item_id)
    GlamScribe.Volunteer.reoffer_item(item_id)
  end

  def refresh_item_status(item_id) do
    counts =
      Repo.all(
        from p in Page,
          where: p.item_id == ^item_id,
          group_by: p.status,
          select: {p.status, count(p.id)}
      )
      |> Map.new()

    status =
      cond do
        Enum.any?(~w(processing queued offered leased), &(Map.get(counts, &1, 0) > 0)) ->
          "processing"

        Map.get(counts, "disputed", 0) > 0 ->
          "disputed"

        Map.get(counts, "error", 0) > 0 ->
          "errors"

        Map.get(counts, "done", 0) > 0 ->
          "done"

        true ->
          "pending"
      end

    # hidden gold-page holders keep their status so they stay out of listings
    Repo.update_all(from(i in Item, where: i.id == ^item_id and i.status != "gold"),
      set: [status: status]
    )

    # its collections' bulk downloads are regenerated (debounced)
    GlamScribe.CollectionExports.item_changed(item_id)
    broadcast(item_id, {:item_updated, item_id})
  end

  # ---- queries ---------------------------------------------------------------

  @doc """
  Collections with library counts, by title: each `%Collection{}` has its
  virtual `items` / `items_done` (linked items, and those whose OCR is
  done) and `pages` / `pages_done` filled in. For grouping/filtering items
  by collection see `collection_item_ids/1`.
  """
  def list_collections do
    item_counts =
      from ci in CollectionItem,
        join: i in Item,
        on: i.id == ci.item_id,
        group_by: ci.collection_id,
        select: %{
          collection_id: ci.collection_id,
          items: count(ci.item_id),
          items_done: filter(count(ci.item_id), i.status == "done")
        }

    page_counts =
      from ci in CollectionItem,
        join: p in Page,
        on: p.item_id == ci.item_id,
        group_by: ci.collection_id,
        select: %{
          collection_id: ci.collection_id,
          pages: count(p.id),
          pages_done: filter(count(p.id), p.status == "done")
        }

    Repo.all(
      from c in Collection,
        left_join: ic in subquery(item_counts),
        on: ic.collection_id == c.id,
        left_join: pc in subquery(page_counts),
        on: pc.collection_id == c.id,
        order_by: [asc: c.title, asc: c.id],
        select_merge: %{
          items: coalesce(ic.items, 0),
          items_done: coalesce(ic.items_done, 0),
          pages: coalesce(pc.pages, 0),
          pages_done: coalesce(pc.pages_done, 0)
        }
    )
  end

  @doc "Ids of the items in a collection (by collection id); never hidden gold holders."
  def collection_item_ids(collection_id) do
    Repo.all(
      from ci in CollectionItem,
        join: i in Item,
        on: i.id == ci.item_id,
        where: ci.collection_id == ^collection_id and i.status != "gold",
        order_by: ci.item_id,
        select: ci.item_id
    )
  end

  def get_item!(id),
    do: Repo.get!(Item, id) |> Repo.preload(pages: from(p in Page, order_by: p.canvas_index))

  def get_page!(item_id, index) do
    Repo.get_by!(Page, item_id: item_id, canvas_index: index)
  end

  # Layout labels that are page furniture, not reading text.
  @furniture ~w(page_number number)

  @doc """
  Reading text of a page: region texts in reading order, minus page
  furniture (page numbers). Pages read in page mode (no per-region text)
  fall back to `page.text` with a lone leading/trailing page-number line
  removed.
  """
  def reading_text(%Page{} = page) do
    # total over whatever is stored: non-map regions, non-string texts and
    # non-numeric orders are ignored (see GlamScribe.PageData)
    regions = if is_list(page.regions), do: Enum.filter(page.regions, &is_map/1), else: []

    if Enum.any?(regions, &text?(&1["text"])) do
      regions
      |> Enum.with_index()
      |> Enum.sort_by(fn {r, i} -> {reading_order(r["order"]), i} end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&(&1["label"] in @furniture))
      |> Enum.map(& &1["text"])
      |> Enum.filter(&text?/1)
      |> Enum.join("\n\n")
    else
      strip_page_number_lines(if is_binary(page.text), do: page.text, else: "")
    end
  end

  defp text?(t), do: is_binary(t) and t != ""

  defp reading_order(o) when is_number(o), do: o
  defp reading_order(_), do: 0

  @page_num_line ~r/^\s*[-–—(\[]?\s*(\d{1,4}|[ivxlcdm]{1,7})\s*[-–—)\]]?\s*$/iu

  defp strip_page_number_lines(text) do
    # String.split/2 always gives at least one line
    [first | rest] = lines = String.split(text, "\n")
    lines = if Regex.match?(@page_num_line, first), do: rest, else: lines

    lines =
      case Enum.reverse(lines) do
        [last | rest] ->
          if Regex.match?(@page_num_line, last), do: Enum.reverse(rest), else: lines

        [] ->
          []
      end

    lines |> Enum.join("\n") |> String.trim()
  end

  @doc "Per-page reading text for an item: [%{index, label, text, status}]."
  def reading_pages(item_id) do
    Repo.all(from p in Page, where: p.item_id == ^item_id, order_by: p.canvas_index)
    |> Enum.map(
      &%{index: &1.canvas_index, label: &1.label, status: &1.status, text: reading_text(&1)}
    )
  end

  @doc "Full plain text of an item (page furniture removed), pages separated by labels."
  def item_text(item_id) do
    item_id
    |> reading_pages()
    |> Enum.map(fn p -> "--- #{p.label} ---\n\n#{p.text}" end)
    |> Enum.join("\n\n")
  end

  # ---- lightweight queries for the web UI --------------------------------------

  @doc """
  An item without its pages preloaded. Items that only hold hidden gold
  pages (status "gold") don't exist for the public: `Ecto.NoResultsError`
  (a 404) like an unknown id.
  """
  def get_item_summary!(id),
    do:
      Repo.one!(from i in Item, where: i.id == ^id and i.status != "gold", preload: :institution)

  @doc "Page metadata (no text/regions) for an item, in canvas order."
  def list_page_summaries(item_id) do
    Repo.all(
      from p in Page,
        where: p.item_id == ^item_id,
        order_by: p.canvas_index,
        select: ^page_summary_fields()
    )
  end

  @doc "Page metadata (no text/regions) for a single page id."
  def get_page_summary!(page_id) do
    Repo.one!(from p in Page, where: p.id == ^page_id, select: ^page_summary_fields())
  end

  defp page_summary_fields,
    do: [
      :id,
      :item_id,
      :canvas_index,
      :canvas_id,
      :label,
      :image_service,
      :width,
      :height,
      :status,
      :pipeline
    ]

  def get_page_by_id!(page_id), do: Repo.get!(Page, page_id)
end
