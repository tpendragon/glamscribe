defmodule GlamScribe.Library.Browse do
  @moduledoc """
  Queries behind the public library: the paginated, filterable item index
  (`/`) and windowed page lists for the item viewer (`/items/:id`).

  ## Index

  Keyset (seek) pagination rather than offsets: the cursor is the last row's
  sort key plus its id, so every page is an index range scan however deep the
  visitor goes, and rows don't shift between pages while OCR progress and new
  ingests change the table underneath. The price is no "jump to page 37",
  which a browse-by-filter UI doesn't need.

  Per-item progress is read from `items.pages_done` (kept current by a trigger
  on `pages`) and the generated `ocr_state` / `progress_bp` columns, so listing
  never aggregates `pages`. Facet counts for the status tabs come from one
  aggregate query over `items` (`counts/1`).

  Filters are applied by `apply_filter/2`, one clause per key of the filter map; a
  collection filter is one more clause (see the note there) plus a `parse/1`
  line for its URL param.
  """

  import Ecto.Query
  alias GlamScribe.Repo
  alias GlamScribe.Library.{Institution, Item, Page}

  @per_page 24
  @states ~w(done in_progress waiting)
  @sorts ~w(recent title progress)
  # sort param => {column, direction}; the item id breaks ties in the same direction
  @sort_keys %{
    "recent" => {:inserted_at, :desc},
    "title" => {:sort_title, :asc},
    "progress" => {:progress_bp, :desc}
  }
  @max_terms 8
  @max_q 200

  def per_page, do: @per_page
  def sorts, do: @sorts

  @type filters :: %{
          q: String.t(),
          status: String.t() | nil,
          lang: String.t() | nil,
          collection: String.t() | nil,
          institution: String.t() | nil,
          sort: String.t(),
          after: String.t() | nil,
          before: String.t() | nil
        }

  # ---- URL params --------------------------------------------------------------

  @doc """
  Normalises index URL params into a filter map. Unknown or malformed values
  fall back to the defaults, so any URL renders something sensible.
  """
  @spec parse(map()) :: filters()
  def parse(params) when is_map(params) do
    %{
      q: params |> str("q") |> String.slice(0, @max_q),
      status: if(str(params, "status") in @states, do: params["status"]),
      lang: blank_to_nil(str(params, "lang")),
      collection: blank_to_nil(str(params, "collection")),
      institution: params |> str("institution") |> String.downcase() |> blank_to_nil(),
      sort: if(str(params, "sort") in @sorts, do: params["sort"], else: "recent"),
      after: blank_to_nil(str(params, "after")),
      before: blank_to_nil(str(params, "before"))
    }
  end

  defp str(params, key) do
    case Map.get(params, key) do
      s when is_binary(s) -> String.trim(s)
      _ -> ""
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(s), do: s

  @doc "URL query params for a filter map, defaults omitted (inverse of `parse/1`)."
  @spec to_params(filters() | map()) :: keyword()
  def to_params(filters) do
    [
      q: if(filters[:q] not in [nil, ""], do: filters.q),
      status: filters[:status],
      lang: filters[:lang],
      collection: filters[:collection],
      institution: filters[:institution],
      sort: if(filters[:sort] not in [nil, "recent"], do: filters.sort),
      after: filters[:after],
      before: filters[:before]
    ]
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
  end

  @doc "True when any search/filter (not sort or page) is active."
  def filtered?(f),
    do:
      f.q != "" or f.status != nil or f.lang != nil or f[:collection] != nil or
        f[:institution] != nil

  # ---- index -------------------------------------------------------------------

  @doc """
  One page of index entries for `filters`.

  Returns `%{entries: [...], prev: cursor | nil, next: cursor | nil}`; pass a
  cursor back as `:before` / `:after` to move a page.
  """
  def list(filters) do
    {key, dir} = Map.fetch!(@sort_keys, filters.sort)

    {mode, cursor} =
      cond do
        c = filters.after && decode_cursor(filters.after, key) -> {:after, c}
        c = filters.before && decode_cursor(filters.before, key) -> {:before, c}
        true -> {:first, nil}
      end

    # walking backwards: flip the order, then flip the rows back
    scan_dir = if mode == :before, do: flip(dir), else: dir

    rows =
      filters
      |> filtered_items()
      |> seek(key, scan_dir, cursor)
      |> order_by([item: i], [{^scan_dir, field(i, ^key)}, {^scan_dir, i.id}])
      |> limit(^(@per_page + 1))
      |> entry_select()
      |> Repo.all()

    more? = length(rows) > @per_page
    rows = Enum.take(rows, @per_page)

    case mode do
      :first ->
        page(rows, key, false, more?)

      # a stale cursor past the end: start over rather than show nothing
      :after when rows == [] ->
        list(%{filters | before: nil, after: nil})

      :after ->
        page(rows, key, true, more?)

      # fewer than a full page before the cursor: we're back at the start
      :before when not more? ->
        list(%{filters | before: nil, after: nil})

      :before ->
        page(Enum.reverse(rows), key, true, true)
    end
  end

  defp page(rows, key, has_prev?, has_next?) do
    %{
      entries: rows,
      prev: if(has_prev? and rows != [], do: encode_cursor(hd(rows), key)),
      next: if(has_next? and rows != [], do: encode_cursor(List.last(rows), key))
    }
  end

  defp flip(:asc), do: :desc
  defp flip(:desc), do: :asc

  defp seek(q, _key, _dir, nil), do: q

  defp seek(q, key, :asc, {v, id}),
    do: where(q, [item: i], fragment("(?, ?) > (?, ?)", field(i, ^key), i.id, ^v, ^id))

  defp seek(q, key, :desc, {v, id}),
    do: where(q, [item: i], fragment("(?, ?) < (?, ?)", field(i, ^key), i.id, ^v, ^id))

  @doc "Status-tab counts for `filters` (its own status filter ignored), in one query."
  def counts(filters) do
    filters
    |> Map.put(:status, nil)
    |> filtered_items()
    |> select([item: i], %{
      all: count(i.id),
      done: filter(count(i.id), i.ocr_state == "done"),
      in_progress: filter(count(i.id), i.ocr_state == "in_progress"),
      waiting: filter(count(i.id), i.ocr_state == "waiting"),
      pages: coalesce(sum(i.page_count), 0),
      pages_done: coalesce(sum(i.pages_done), 0)
    })
    |> Repo.one()
  end

  @doc "Languages in item metadata with their item counts, most common first."
  def languages(limit \\ 60) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT l, count(*) FROM items, unnest(languages) AS l
        WHERE status <> 'gold' AND l <> ''
        GROUP BY l ORDER BY count(*) DESC, l LIMIT $1
        """,
        [limit]
      )

    Enum.map(rows, fn [l, n] -> {l, n} end)
  end

  @doc "A single index entry (for live updates), or nil if hidden/missing."
  def get_entry(id) do
    %{q: "", status: nil, lang: nil, collection: nil, institution: nil}
    |> filtered_items()
    |> where([item: i], i.id == ^id)
    |> entry_select()
    |> Repo.one()
  end

  defp filtered_items(filters) do
    base =
      from i in Item,
        as: :item,
        # items that exist only to hold hidden gold pages
        where: i.status != "gold"

    Enum.reduce(filters, base, &apply_filter/2)
  end

  defp apply_filter({:q, q}, query) when is_binary(q) and q != "" do
    q
    |> String.split(~r/\s+/u, trim: true)
    |> Enum.take(@max_terms)
    |> Enum.reduce(query, fn term, acc ->
      # gin_trgm_ops index on label serves ILIKE '%term%' (3+ chars)
      where(acc, [item: i], ilike(i.label, ^"%#{escape_like(term)}%"))
    end)
  end

  defp apply_filter({:status, s}, query) when s in @states,
    do: where(query, [item: i], i.ocr_state == ^s)

  defp apply_filter({:lang, l}, query) when is_binary(l),
    do: where(query, [item: i], fragment("? @> ARRAY[?]::text[]", i.languages, ^l))

  # by collection slug: an EXISTS on collection_items (pk collection_id,
  # item_id; indexed on item_id), so list/1 and counts/1 pick it up unchanged
  defp apply_filter({:collection, slug}, query) when is_binary(slug) do
    where(
      query,
      [item: i],
      exists(
        from ci in "collection_items",
          join: c in "collections",
          on: c.id == ci.collection_id,
          where: ci.item_id == parent_as(:item).id and c.slug == ^slug,
          select: 1
      )
    )
  end

  # by institution domain (items.institution_id is indexed)
  defp apply_filter({:institution, domain}, query) when is_binary(domain) do
    where(
      query,
      [item: i],
      i.institution_id in subquery(
        from inst in "institutions", where: inst.domain == ^domain, select: inst.id
      )
    )
  end

  defp apply_filter(_other, query), do: query

  defp escape_like(term), do: String.replace(term, ["\\", "%", "_"], &("\\" <> &1))

  defp entry_select(query) do
    from [item: i] in query,
      left_join: p in Page,
      on: p.item_id == i.id and p.canvas_index == 0,
      left_join: inst in Institution,
      on: inst.id == i.institution_id,
      select: %{
        institution: inst.name,
        institution_domain: inst.domain,
        id: i.id,
        label: i.label,
        page_count: i.page_count,
        pages_done: i.pages_done,
        ocr_state: i.ocr_state,
        progress_bp: i.progress_bp,
        languages: i.languages,
        sort_title: i.sort_title,
        inserted_at: i.inserted_at,
        viewing_direction: i.viewing_direction,
        creator:
          fragment(
            "coalesce(?->>'Creator', ?->>'Author', ?->>'Contributor')",
            i.metadata,
            i.metadata,
            i.metadata
          ),
        date: fragment("coalesce(?->>'Date', ?->>'Date Created')", i.metadata, i.metadata),
        thumb: p.image_service,
        thumb_width: p.width,
        thumb_height: p.height
      }
  end

  # ---- cursors -----------------------------------------------------------------

  defp encode_cursor(row, key) do
    v =
      case Map.fetch!(row, key) do
        %NaiveDateTime{} = dt -> NaiveDateTime.to_iso8601(dt)
        # sort_title and progress_bp are non-null generated columns
        other -> other
      end

    [v, row.id] |> Jason.encode!() |> Base.url_encode64(padding: false)
  end

  @doc false
  def decode_cursor(cursor, key) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, [v, id]} when is_binary(id) <- Jason.decode(json),
         {:ok, v} <- cast_cursor(key, v) do
      {v, id}
    else
      _ -> nil
    end
  end

  defp cast_cursor(:inserted_at, v) when is_binary(v), do: NaiveDateTime.from_iso8601(v)
  defp cast_cursor(:sort_title, v) when is_binary(v), do: {:ok, v}
  defp cast_cursor(:progress_bp, v) when is_integer(v), do: {:ok, v}
  defp cast_cursor(_, _), do: :error

  # ---- item viewer -------------------------------------------------------------

  @doc "`{total, done}` page counts for an item, in one aggregate query."
  def page_counts(item_id) do
    Repo.one(
      from p in Page,
        where: p.item_id == ^item_id,
        select: {count(p.id), filter(count(p.id), p.status == "done")}
    )
  end

  @summary_fields [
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

  @doc "Page metadata (no text/regions) for canvas indexes `first..last`."
  def page_summaries(item_id, first, last) do
    Repo.all(
      from p in Page,
        where: p.item_id == ^item_id and p.canvas_index >= ^first and p.canvas_index <= ^last,
        order_by: p.canvas_index,
        select: struct(p, ^@summary_fields)
    )
  end

  @doc "Reading text (see `Library.reading_text/1`) for canvas indexes `first..last`."
  def reading_pages(item_id, first, last) do
    Repo.all(
      from p in Page,
        where: p.item_id == ^item_id and p.canvas_index >= ^first and p.canvas_index <= ^last,
        order_by: p.canvas_index,
        select: struct(p, [:id, :canvas_index, :label, :status, :text, :regions])
    )
    |> Enum.map(&reading_entry/1)
  end

  @doc "Reading-text entry for a single page."
  def reading_page(page_id) do
    Repo.one!(
      from p in Page,
        where: p.id == ^page_id,
        select: struct(p, [:id, :canvas_index, :label, :status, :text, :regions])
    )
    |> reading_entry()
  end

  defp reading_entry(p) do
    %{
      id: p.id,
      index: p.canvas_index,
      label: p.label,
      status: p.status,
      text: GlamScribe.Library.reading_text(p)
    }
  end
end
