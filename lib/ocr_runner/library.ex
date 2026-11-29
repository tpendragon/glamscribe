defmodule OcrRunner.Library do
  @moduledoc """
  Items (IIIF manifests) and their pages, plus bulk processing via Oban.

      Library.ingest("https://digital-collections.princeton.edu/i/.../item/<uuid>")
      # => fetches manifest, creates item + pages, enqueues one job per page
  """

  import Ecto.Query
  alias OcrRunner.{IIIF, Repo, Router}
  alias OcrRunner.Library.{Collection, CollectionItem, Item, Page}
  alias OcrRunner.Workers.ProcessPage

  @topic "library"
  def subscribe, do: Phoenix.PubSub.subscribe(OcrRunner.PubSub, @topic)
  def subscribe(item_id), do: Phoenix.PubSub.subscribe(OcrRunner.PubSub, @topic <> ":" <> item_id)

  def broadcast(item_id, msg) do
    Phoenix.PubSub.broadcast(OcrRunner.PubSub, @topic, msg)
    Phoenix.PubSub.broadcast(OcrRunner.PubSub, @topic <> ":" <> item_id, msg)
  end

  @doc """
  Ingest an item and send every page for OCR (`dispatch/3`).

  The fetched source manifest is stored (`OcrRunner.IIIF.ManifestStore`),
  replacing an earlier copy: re-ingesting is how an admin refreshes it.

  Options: `:pipeline` (default: chosen by `OcrRunner.Router`), `:pages`
  (a range/list of canvas indexes to limit processing), `:enqueue` (default
  true; false only creates the item and pages).
  """
  def ingest(input, opts \\ []) do
    with {:ok, m} <- IIIF.resolve(input) do
      url = m.manifest_url

      route = Router.route_item(m)
      pipeline = Keyword.get(opts, :pipeline) || route.pipeline

      {:ok, item} =
        %Item{}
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
            {:replace, [:label, :metadata, :pipeline, :status, :page_count, :route, :updated_at]},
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

        dispatch(item, Enum.filter(pages, &(&1.canvas_index in sel_idx)), pipeline)
      end

      broadcast(item.id, {:item_updated, item.id})
      {:ok, item}
    end
  end

  defp json(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: to_string(v)
  defp json(v) when is_list(v), do: Enum.map(v, &json/1)
  defp json(v), do: v

  @doc """
  Where queued pages are read (`config :ocr_runner, :process_with`):

    * `:volunteers` (default): offered at `/contribute`, read on volunteers'
      machines (browsers, and command-line workers via `mix ocr.volunteer`);
    * `:local`: an Oban job per page, run by our own worker node
      (`OCR_ROLE=worker`); opt in with `OCR_PROCESS_WITH=local`.
  """
  def process_with, do: Application.get_env(:ocr_runner, :process_with, :volunteers)

  defp dispatch(item, pages, pipeline) do
    case process_with() do
      :volunteers ->
        OcrRunner.Volunteer.offer_item(item.id, 1, Enum.map(pages, & &1.canvas_index))

      _ ->
        Enum.each(pages, &enqueue_page(&1, pipeline))
    end
  end

  def enqueue_page(%Page{} = page, pipeline) do
    page |> Page.changeset(%{status: "queued", pipeline: pipeline}) |> Repo.update!()
    %{page_id: page.id, pipeline: pipeline} |> ProcessPage.new() |> Oban.insert!()
  end

  def reprocess_item(item_id, pipeline) do
    item = get_item!(item_id)
    item |> Item.changeset(%{pipeline: pipeline, status: "queued"}) |> Repo.update!()
    OcrRunner.Workers.RefreshManifest.enqueue(item_id)

    case process_with() do
      :volunteers -> OcrRunner.Volunteer.reoffer_item(item_id)
      _ -> Enum.each(item.pages, &enqueue_page(&1, pipeline))
    end
  end

  @doc "Run the pipeline for one page and persist results."
  def process_page(page_id, pipeline) do
    # keep the updated struct: changesets against the old one would see
    # status "done" as unchanged when re-processing a finished page
    page =
      Repo.get!(Page, page_id)
      |> Repo.preload(:item)
      |> Page.changeset(%{status: "processing"})
      |> Repo.update!()

    broadcast(page.item_id, {:page_updated, page.item_id, page.id})

    hints = Router.page_hints(page.item)

    input =
      Map.merge(
        %{image_service: page.image_service, width: page.width, height: page.height},
        hints
      )

    result =
      case OcrRunner.PageProcessor.process(input, pipeline) do
        {:ok, r} ->
          page
          |> Page.changeset(%{
            status: "done",
            pipeline: pipeline,
            text: r.text,
            regions: OcrRunner.Evals.json_safe(r.regions),
            error: nil,
            stats: %{
              "elapsed_ms" => r.elapsed_ms,
              "layout_ms" => r.layout_ms,
              "layout_model" => r.layout_model,
              "tiers_used" => r.tiers_used,
              "flagged" => r.flagged
            }
          })
          |> Repo.update!()

          :ok

        {:error, e} ->
          page |> Page.changeset(%{status: "error", error: inspect(e)}) |> Repo.update!()
          {:error, e}
      end

    refresh_item_status(page.item_id)
    broadcast(page.item_id, {:page_updated, page.item_id, page.id})
    result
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
    OcrRunner.CollectionExports.item_changed(item_id)
    broadcast(item_id, {:item_updated, item_id})
  end

  # ---- queries ---------------------------------------------------------------

  def list_items do
    page_counts =
      from p in Page,
        group_by: p.item_id,
        select: %{
          item_id: p.item_id,
          done: filter(count(p.id), p.status == "done"),
          total: count(p.id)
        }

    Repo.all(
      from i in Item,
        left_join: c in subquery(page_counts),
        on: c.item_id == i.id,
        # items that exist only to hold hidden gold pages
        where: i.status != "gold",
        order_by: [desc: i.updated_at],
        select: {i, c.done, c.total}
    )
  end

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
    # non-numeric orders are ignored (see OcrRunner.PageData)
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
    do: Repo.one!(from i in Item, where: i.id == ^id and i.status != "gold")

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
      :label,
      :image_service,
      :width,
      :height,
      :status,
      :pipeline
    ]

  def get_page_by_id!(page_id), do: Repo.get!(Page, page_id)
end
