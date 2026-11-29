defmodule OcrRunner.Dataset do
  @moduledoc """
  The published dataset format, `ocr_runner.page/2`: one JSON record per
  finished page. Documented for people at `/data` and as a JSON Schema at
  `/schema/ocr_runner.page.v2.json` (`priv/static/schema/`).

      %{
        "schema"        => "ocr_runner.page/2",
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
                              "text", "confidence", "layout_score", "model"}],
        "provenance"    => %{"pipeline", "worker_type", "models", "layout_model",
                              "runtime", "client", "route", "contributions", "elapsed_ms"},
        "created_at", "updated_at"   => ISO 8601 UTC
      }

  ## Coordinates

  Stored regions (`page.regions`) carry corner boxes `[x1, y1, x2, y2]` in
  full-resolution pixels of `image_service` (the same convention as
  `OcrRunner.IIIF.region_url/4` and the layout models). Records convert
  them to `[x, y, w, h]` integers — IIIF Image API region order — clamped to
  the image, so a region can be fetched as
  `\#{image_service}/x,y,w,h/full/0/default.jpg` or targeted as
  `canvas#xywh=x,y,w,h`.

  ## Personal data

  Provenance is an allowlist: pipeline, models, runtime and route reason,
  and whether a browser or the command-line worker read the page. Worker
  names, tokens, and who routed a page are never published.

  (`ocr_runner.page/1`, the earlier format, published the raw `stats` map,
  which included the volunteer's name; its endpoint now redirects here.)
  """

  import Ecto.Query
  alias OcrRunner.{Repo, Library, LanguageTags}
  alias OcrRunner.Library.{Item, Page}

  @schema "ocr_runner.page/2"
  @route_keys ~w(pipeline reason scripts language rotate layout table_kind material has_text orthography)

  def schema, do: @schema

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
  Freshness of an item's published outputs, without loading page bodies:
  `%{item: item, pages: done_count, last_modified: NaiveDateTime}`, or nil
  for an unknown item. Used for ETag / Last-Modified.
  """
  def item_freshness(item_id) do
    case Repo.get(Item, item_id) do
      nil ->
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
  A lazy stream of records for every finished page of `item_ids`, items in
  the given order, pages in canvas order. Uses `Repo.stream/2`, so it must
  be run inside `Repo.transaction/2`.
  """
  def stream_records(item_ids) when is_list(item_ids) do
    from(p in Page,
      join: i in Item,
      on: i.id == p.item_id,
      where: p.item_id in ^item_ids and p.status == "done",
      order_by: [fragment("array_position(?::text[], ?)", ^item_ids, p.item_id), p.canvas_index],
      select: {i, p}
    )
    |> Repo.stream(max_rows: 200)
    |> Stream.map(fn {i, p} -> record(i, p) end)
  end

  @doc """
  TODO(integrator, collections): resolve a collection slug to its item ids
  through the `collections` / `collection_items` tables (being added on
  another branch), e.g.

      from ci in "collection_items",
        join: c in "collections", on: c.id == ci.collection_id,
        where: c.slug == ^slug,
        order_by: ci.item_id,
        select: ci.item_id

  returning `{:ok, ids}`, or `:error` for an unknown slug. Until then every
  slug is unknown, so `/collections/:slug/pages.jsonl` answers 404, unless
  a resolver function is set as `:collection_resolver` in the app env (the
  route's tests do that; remove the seam once the real query is here).
  """
  def collection_item_ids(slug) do
    case Application.get_env(:ocr_runner, :collection_resolver) do
      fun when is_function(fun, 1) -> fun.(slug)
      _ -> :error
    end
  end

  @doc "One `ocr_runner.page/2` record."
  def record(%Item{} = item, %Page{} = page) do
    text = Library.reading_text(page)
    route = page.route || (page.stats || %{})["route"] || %{}
    item_route = item.route || %{}
    language_name = route["language"] || item_route["language"]

    %{
      "schema" => @schema,
      "record_id" => "#{item.id}/#{page.canvas_index}",
      "item_id" => item.id,
      "item_label" => item.label,
      "manifest_url" => item.manifest_url,
      "canvas_id" => page.canvas_id,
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
    (page.regions || [])
    |> Enum.with_index()
    |> Enum.sort_by(fn {r, i} -> {order_key(r["order"], i), i} end)
    |> Enum.with_index()
    |> Enum.map(fn {{r, _}, n} ->
      %{
        "id" => "r#{n}",
        "bbox" => xywh(r["bbox"], page.width, page.height),
        "label" => r["label"],
        "order" => n,
        "text" => blank_to_nil(r["text"]),
        "confidence" => confidence(r),
        "layout_score" => number_or_nil(r["score"]),
        "model" => r["model"]
      }
    end)
  end

  defp order_key(o, _i) when is_number(o), do: o
  defp order_key(_, i), do: i

  @doc """
  Corner box `[x1, y1, x2, y2]` (full-resolution pixels) to integer
  `[x, y, w, h]`, clamped to the image when its size is known.

      iex> OcrRunner.Dataset.xywh([10.4, 20.6, 110.5, 70.2], 1000, 1000)
      [10, 21, 101, 49]

      iex> OcrRunner.Dataset.xywh([-5, 0, 2000, 50], 1000, 800)
      [0, 0, 1000, 50]
  """
  def xywh([x1, y1, x2, y2], width, height) do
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
    stats = page.stats || %{}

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
    from_regions = Enum.map(page.regions || [], & &1["model"])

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
  defp public_route(route) when is_map(route), do: Map.take(route, @route_keys)
  defp public_route(_), do: nil

  defp string_or_nil(s) when is_binary(s), do: s
  defp string_or_nil(_), do: nil

  defp integer_or_nil(n) when is_integer(n), do: n
  defp integer_or_nil(n) when is_float(n), do: round(n)
  defp integer_or_nil(_), do: nil
end
