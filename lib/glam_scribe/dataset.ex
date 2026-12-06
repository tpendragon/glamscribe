defmodule GlamScribe.Dataset do
  @moduledoc """
  The published dataset format, `glam_scribe.page/2`: one JSON record per
  finished page. Documented for people at `/data` and as a JSON Schema at
  `/schema/glam_scribe.page.v2.json` (`priv/static/schema/`).

      %{
        "schema"        => "glam_scribe.page/2",
        "record_id"     => "<item_id>/<canvas_index>",
        "item_id", "item_label", "manifest_url",
        "canvas_id", "canvas_index", "canvas_label",
        "image_service", "width", "height",
        "text"          => reading text (region texts in reading order, page numbers removed),
        "text_sha256"   => hex SHA-256 of "text" (UTF-8),
        "languages"     => BCP 47 tags from the catalog, e.g. ["he", "jrb"],
        "language_name" => the catalog's own language string, or nil,
        "scripts"       => ISO 15924 codes, e.g. ["Hebr"],
        "regions"       => [%{"id", "bbox" => [x, y, w, h], "label", "order",
                              "text", "confidence", "layout_score", "model",
                              "source" => "layout" | "model"}],
        "provenance"    => %{"pipeline", "worker_type", "models", "layout_model",
                              "runtime", "client", "route", "contributions", "elapsed_ms"},
        "created_at", "updated_at"   => ISO 8601 UTC
      }

  ## Coordinates

  Stored regions (`page.regions`) carry corner boxes `[x1, y1, x2, y2]` in
  full-resolution pixels of `image_service` (the same convention as
  `GlamScribe.IIIF.region_url/4` and the layout models). Records convert
  them to `[x, y, w, h]` integers — IIIF Image API region order — clamped to
  the image, so a region can be fetched as
  `\#{image_service}/x,y,w,h/full/0/default.jpg` or targeted as
  `canvas#xywh=x,y,w,h`.

  ## Personal data

  Provenance is an allowlist: pipeline, models, runtime and route reason,
  and whether a browser or the command-line worker read the page. Worker
  names, tokens, and who routed a page are never published.

  (`glam_scribe.page/1`, the earlier format, published the raw `stats` map,
  which included the volunteer's name; its endpoint now redirects here.)
  """

  import Ecto.Query
  alias GlamScribe.{Repo, Library, LanguageTags}
  alias GlamScribe.Library.{Item, Page}

  @schema "glam_scribe.page/2"
  # bumped when records change within the schema, so stored exports
  # regenerate (2: manifest_url and canvas_id are GlamScribe's; 3: regions'
  # source)
  @format_rev 3

  @doc "The record format's name."
  def schema, do: @schema

  @route_keys ~w(pipeline reason scripts language rotate layout table_kind material has_text orthography)

  @doc "Records for an item's finished pages, or nil if the item doesn't exist."
  def item_records(item_id) do
    case Repo.get(Item, item_id) do
      nil ->
        nil

      item ->
        from(p in Page,
          where: p.item_id == ^item_id and p.status == "done",
          order_by: p.canvas_index
        )
        |> Repo.all()
        |> Enum.map(&record(item, &1))
    end
  end

  @doc """
  The record for canvas `index` of `item`: `{:ok, record}`, `{:ok, nil}`
  when the page isn't finished, or `:error` when there's no such page.
  """
  def canvas_record(%Item{} = item, index) do
    case Repo.get_by(Page, item_id: item.id, canvas_index: index) do
      nil -> :error
      %Page{status: "done"} = page -> {:ok, record(item, page)}
      _ -> {:ok, nil}
    end
  end

  @doc """
  Like `canvas_record/2`, but also the source manifest's canvas id:
  `{:ok, source_canvas_id, record | nil}`, or `:error` for no such canvas.
  """
  def canvas_source_record(%Item{} = item, index) do
    case Repo.get_by(Page, item_id: item.id, canvas_index: index) do
      nil -> :error
      %Page{status: "done"} = page -> {:ok, page.canvas_id, record(item, page)}
      page -> {:ok, page.canvas_id, nil}
    end
  end

  @doc """
  The indexes of the finished canvases just before and after canvas
  `index` of an item: `{prev | nil, next | nil}` (two index lookups).
  """
  def done_neighbours(item_id, index) do
    done =
      from p in Page, where: p.item_id == ^item_id and p.status == "done", select: p.canvas_index

    {Repo.one(
       from p in done, where: p.canvas_index < ^index, order_by: [desc: p.canvas_index], limit: 1
     ),
     Repo.one(
       from p in done, where: p.canvas_index > ^index, order_by: [asc: p.canvas_index], limit: 1
     )}
  end

  @doc """
  Freshness of an item's published outputs, without loading page bodies:
  `%{item: item, pages: done_count, last_modified: NaiveDateTime}`, or nil
  for an unknown item, or one that only holds hidden gold pages (status
  "gold": no download, IIIF document or annotation of it exists). Used for
  ETag / Last-Modified, and as the gate for every per-item response.
  """
  def item_freshness(item_id) do
    case Repo.get(Item, item_id) do
      nil ->
        nil

      %Item{status: "gold"} ->
        nil

      item ->
        {count, max_updated} =
          Repo.one(
            from p in Page,
              where: p.item_id == ^item_id and p.status == "done",
              select: {count(p.id), max(p.updated_at)}
          )

        %{item: item, pages: count, last_modified: latest(item.updated_at, max_updated)}
    end
  end

  defp latest(a, nil), do: a
  defp latest(a, b), do: if(NaiveDateTime.compare(a, b) == :lt, do: b, else: a)

  @doc """
  Records for every finished page of `item_ids`, as a lazy stream of
  batches (lists of up to `batch_size` records), ordered by item id, then
  canvas index.

  Each batch is its own short query, paginated by key on
  `(item_id, canvas_index)` (the pages' unique index): no transaction is
  open and no connection is checked out between batches, so a consumer can
  take as long as it likes over each one (`GlamScribe.CollectionExports`
  writes them to a file).
  """
  def record_batches(item_ids, batch_size \\ 500)
      when is_list(item_ids) and is_integer(batch_size) and batch_size > 0 do
    Stream.unfold(:start, fn
      :done ->
        nil

      cursor ->
        case Repo.all(batch_query(item_ids, cursor, batch_size)) do
          [] ->
            nil

          rows ->
            {_item, last} = List.last(rows)

            next =
              if length(rows) < batch_size,
                do: :done,
                else: {last.item_id, last.canvas_index}

            {Enum.map(rows, fn {i, p} -> record(i, p) end), next}
        end
    end)
  end

  defp batch_query(item_ids, cursor, limit) do
    q =
      from(p in Page,
        join: i in Item,
        on: i.id == p.item_id,
        where: p.item_id in ^item_ids and p.status == "done",
        order_by: [p.item_id, p.canvas_index],
        limit: ^limit,
        select: {i, p}
      )

    case cursor do
      :start ->
        q

      {item_id, index} ->
        where(q, [p], fragment("(?, ?) > (?, ?)", p.item_id, p.canvas_index, ^item_id, ^index))
    end
  end

  @doc """
  A cheap fingerprint of everything the records of `item_ids` depend on
  (finished-page count and newest update, items' newest update, the item
  list and the record format), without loading page bodies: when it hasn't
  changed, neither have the records.
  """
  def records_fingerprint(item_ids) when is_list(item_ids) do
    {pages, max_page} =
      Repo.one(
        from p in Page,
          where: p.item_id in ^item_ids and p.status == "done",
          select: {count(p.id), max(p.updated_at)}
      )

    max_item = Repo.one(from i in Item, where: i.id in ^item_ids, select: max(i.updated_at))

    [@schema, @format_rev, length(item_ids), :erlang.phash2(item_ids), pages, max_page, max_item]
    |> Enum.map_join("|", &to_string/1)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc "One `glam_scribe.page/2` record."
  def record(%Item{} = item, %Page{} = page) do
    text = Library.reading_text(page)
    route = map_or_empty(page.route || map_or_empty(page.stats)["route"])
    item_route = map_or_empty(item.route)
    language_name = route["language"] || item_route["language"]

    %{
      "schema" => @schema,
      "record_id" => "#{item.id}/#{page.canvas_index}",
      "item_id" => item.id,
      "item_label" => item.label,
      # GlamScribe's manifest, not the source's: the holding library's
      # manifest URLs aren't published (scrapers)
      "manifest_url" => GlamScribeWeb.DataLinks.manifest(item.id),
      # GlamScribe's canvas (the annotations' target), not the source's,
      # whose ids embed the source manifest URL
      "canvas_id" =>
        GlamScribe.IIIF.Annotations.canvas_id(
          GlamScribeWeb.DataLinks.iiif_base(item.id),
          page.canvas_index
        ),
      "canvas_index" => page.canvas_index,
      "canvas_label" => page.label,
      "image_service" => page.image_service,
      "width" => page.width,
      "height" => page.height,
      "text" => text,
      "text_sha256" => :crypto.hash(:sha256, text) |> Base.encode16(case: :lower),
      "languages" => LanguageTags.languages(language_name),
      "language_name" => language_name,
      "scripts" => LanguageTags.scripts(route["scripts"] || item_route["expected_scripts"]),
      "regions" => regions(page),
      "provenance" => provenance(page, route),
      "created_at" => iso(page.inserted_at),
      "updated_at" => iso(page.updated_at)
    }
  end

  defp iso(nil), do: nil

  defp iso(%NaiveDateTime{} = t),
    do: t |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_iso8601() |> Kernel.<>("Z")

  # ---- regions -------------------------------------------------------------

  @doc """
  Regions in reading order (stored `order`, then position), renumbered
  0..n-1, with boxes converted from `[x1, y1, x2, y2]` to `[x, y, w, h]`.
  """
  def regions(%Page{} = page) do
    page
    |> map_regions()
    |> Enum.with_index()
    |> Enum.sort_by(fn {r, i} -> {order_key(r["order"], i), i} end)
    |> Enum.with_index()
    |> Enum.map(fn {{r, _}, n} ->
      %{
        "id" => "r#{n}",
        "bbox" => xywh(r["bbox"], page.width, page.height),
        "label" => string_or_nil(r["label"]),
        "order" => n,
        "text" => blank_to_nil(r["text"]),
        "confidence" => confidence(r),
        "layout_score" => number_or_nil(r["score"]),
        "model" => string_or_nil(r["model"]),
        # the reading model's own box, or the layout model's (whether or
        # not the reading used it)
        "source" => if(r["source"] == "model", do: "model", else: "layout")
      }
    end)
  end

  defp order_key(o, _i) when is_number(o), do: o
  defp order_key(_, i), do: i

  @doc """
  Corner box `[x1, y1, x2, y2]` (full-resolution pixels) to integer
  `[x, y, w, h]`, clamped to the image when its size is known.

      iex> GlamScribe.Dataset.xywh([10.4, 20.6, 110.5, 70.2], 1000, 1000)
      [10, 21, 101, 49]

      iex> GlamScribe.Dataset.xywh([-5, 0, 2000, 50], 1000, 800)
      [0, 0, 1000, 50]
  """
  def xywh([x1, y1, x2, y2], width, height)
      when is_number(x1) and is_number(y1) and is_number(x2) and is_number(y2) do
    x = x1 |> round() |> clamp(width)
    y = y1 |> round() |> clamp(height)
    w = (x2 |> round() |> clamp(width)) - x
    h = (y2 |> round() |> clamp(height)) - y
    [x, y, max(w, 0), max(h, 0)]
  end

  def xywh(_, _, _), do: [0, 0, 0, 0]

  defp clamp(v, nil), do: max(v, 0)
  defp clamp(v, max), do: v |> max(0) |> min(max)

  # recognition confidence of the attempt that was kept: exp(mean token logprob)
  defp confidence(r) do
    attempt =
      Enum.find(List.wrap(r["attempts"]), &(is_map(&1) and &1["tier"] == r["tier"]))

    case attempt && attempt["confidence"] do
      %{"mean_logprob" => lp} when is_number(lp) -> Float.round(:math.exp(lp), 4)
      _ -> nil
    end
  end

  defp blank_to_nil(s) when is_binary(s) and s != "", do: s
  defp blank_to_nil(_), do: nil

  defp number_or_nil(n) when is_number(n), do: n
  defp number_or_nil(_), do: nil

  # ---- provenance ----------------------------------------------------------

  defp provenance(page, route) do
    stats = map_or_empty(page.stats)

    %{
      "pipeline" => page.pipeline,
      "worker_type" => worker_type(page.pipeline, stats),
      "models" => models(page, stats),
      "layout_model" => string_or_nil(stats["layout_model"]),
      "runtime" => string_or_nil(stats["runtime"]),
      "client" => string_or_nil(stats["client"]),
      "route" => public_route(route),
      "contributions" => integer_or_nil(stats["contributions"]),
      "elapsed_ms" => integer_or_nil(stats["elapsed_ms"])
    }
  end

  @doc """
  Who read the page, by kind only: `"browser"` (the volunteer page),
  `"cli"` (the command-line worker, which reports `client`), `"coordinator"`
  (processed on the server), or nil when no reader was needed.
  """
  def worker_type("volunteer:none", _), do: nil

  def worker_type("volunteer:" <> _, stats) do
    if is_binary(stats["client"]), do: "cli", else: "browser"
  end

  def worker_type(nil, _), do: nil
  def worker_type(_, _), do: "coordinator"

  defp models(page, stats) do
    from_regions = Enum.map(map_regions(page), & &1["model"])

    from_stats =
      List.wrap(stats["models"])
      |> Enum.map(fn
        %{"name" => n} -> n
        n -> n
      end)

    (from_regions ++ from_stats ++ [stats["model"]])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp public_route(route) when map_size(route) == 0, do: nil
  defp public_route(route), do: Map.take(route, @route_keys)

  # stored rows may hold anything (see GlamScribe.PageData): records are total
  defp map_or_empty(m) when is_map(m), do: m
  defp map_or_empty(_), do: %{}

  defp map_regions(%Page{regions: rs}) when is_list(rs), do: Enum.filter(rs, &is_map/1)
  defp map_regions(_), do: []

  defp string_or_nil(s) when is_binary(s), do: s
  defp string_or_nil(_), do: nil

  defp integer_or_nil(n) when is_integer(n), do: n
  defp integer_or_nil(n) when is_float(n), do: round(n)
  defp integer_or_nil(_), do: nil
end
