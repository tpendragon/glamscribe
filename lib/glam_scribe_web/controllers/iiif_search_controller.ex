defmodule GlamScribeWeb.IIIFSearchController do
  @moduledoc """
  IIIF Content Search inside one item's OCR (`GlamScribe.Search`), versions
  1 (Mirador, Universal Viewer) and 2 (Clover):

      GET /iiif/items/:id/search/1?q=...&page=n     hits on our forked canvases
      GET /iiif/items/:id/search/2?q=...&page=n
      GET /iiif/search/1/:manifest?q=...&page=n     hits on the source manifest's
      GET /iiif/search/2/:manifest?q=...&page=n     canvases (`:manifest` its URL,
                                                    percent-encoded as one segment)

  Our forked manifests advertise the first two once a page is read; a
  library can add the last two to its own manifest. They're paths, not
  `?manifest=`, because Mirador and the Universal Viewer search
  `<service id>?q=...`. A manifest we don't have answers no hits (200), as
  `/iiif/annotations` does.

  `page` is 0-based, #{GlamScribe.Search.page_size()} hits a page. `motivation`, `date` and
  `user` aren't supported and are listed in `ignored`. An unknown or gold
  item is a 404. The ETag (the item's freshness, the index format and the
  query) is checked before searching, so an unchanged answer costs one
  query. Limited per address (`GlamScribeWeb.Plugs.RateLimit`, `:search`)
  and in how many run at once (`GlamScribe.Search.Slots`): a 503 with
  `Retry-After` when every slot is taken or a search runs too long.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.{Dataset, ManifestLookup, Search}
  alias GlamScribe.IIIF.SearchResponse
  alias GlamScribe.Search.Query
  alias GlamScribeWeb.{DataLinks, DownloadController, Freshness}

  @types %{
    1 => ~s(application/ld+json; profile="http://iiif.io/api/search/1/context.json"),
    2 => ~s(application/ld+json; profile="http://iiif.io/api/search/2/context.json")
  }
  @unsupported ~w(motivation date user)

  def item_v1(conn, params), do: item(conn, params, 1)
  def item_v2(conn, params), do: item(conn, params, 2)
  def source_v1(conn, params), do: source(conn, params, 1)
  def source_v2(conn, params), do: source(conn, params, 2)

  defp item(conn, %{"id" => id} = params, version) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      url = fn page -> url(~p"/iiif/items/#{id}/search/#{version}?#{query(params, page)}") end
      answer(conn, params, version, :item, item, fresh, url)
    end)
  end

  defp source(conn, %{"manifest" => manifest} = params, version) do
    url = fn page ->
      url(~p"/iiif/search/#{version}/#{manifest}?#{query(params, page)}")
    end

    with {:ok, source} <- ManifestLookup.parse(manifest),
         %{} = item <- ManifestLookup.find_item(source, GlamScribeWeb.Endpoint.url()),
         %{} = fresh <- Dataset.item_freshness(item.id) do
      answer(conn, params, version, :source, item, fresh, url)
    else
      {:error, :invalid} ->
        conn |> put_status(:bad_request) |> json(%{error: "invalid_manifest"})

      nil ->
        body = render(version, %{total: 0, hits: []}, params, :source, nil, url)

        conn
        |> put_resp_content_type(@types[version], nil)
        |> Freshness.send_etagged(Jason.encode!(body))
    end
  end

  defp answer(conn, params, version, mode, item, fresh, url) do
    terms = Query.parse(params["q"])
    page = page(params["page"])

    version_key =
      {version, mode, item.id, fresh.last_modified, fresh.pages, Search.rev(), terms, page,
       ignored(params), url.(page)}

    etag =
      ~s("#{:crypto.hash(:sha256, :erlang.term_to_binary(version_key)) |> Base.url_encode64(padding: false) |> binary_part(0, 27)}")

    # only the ETag: it changes with the index format and the query, which
    # the item's modification time doesn't
    conn =
      conn
      |> put_resp_content_type(@types[version], nil)
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", "public, max-age=60")

    cond do
      Freshness.etag_matches?(conn, etag) -> send_resp(conn, 304, "")
      terms == [] -> send_answer(conn, version, %{total: 0, hits: []}, params, mode, item, url)
      true -> search(conn, version, terms, page, params, mode, item, url)
    end
  end

  defp search(conn, version, terms, page, params, mode, item, url) do
    result =
      Search.Slots.run(fn ->
        Search.ensure_indexed(item)
        Search.search(item, terms, page)
      end)

    case result do
      {:ok, %{} = results} -> send_answer(conn, version, results, params, mode, item, url)
      _busy_or_timeout -> unavailable(conn)
    end
  end

  defp send_answer(conn, version, results, params, mode, item, url) do
    body = render(version, results, params, mode, DataLinks.iiif_base(item.id), url)
    send_resp(conn, 200, Jason.encode!(body))
  end

  # too many searches at once, or one too slow: try again shortly
  defp unavailable(conn) do
    conn
    |> delete_resp_header("etag")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("retry-after", "5")
    |> put_resp_content_type("application/json")
    |> send_resp(503, Jason.encode!(%{error: "busy", retry_after: 5}))
  end

  defp render(version, results, params, mode, base, url) do
    opts = [
      base: base,
      mode: mode,
      url: url,
      page: page(params["page"]),
      page_size: Search.page_size(),
      ignored: ignored(params)
    ]

    if version == 1, do: SearchResponse.v1(results, opts), else: SearchResponse.v2(results, opts)
  end

  # the answer's query string: q, and the page unless it's the first or the whole
  defp query(params, page) do
    [q: params["q"] || ""] ++ if(is_integer(page) and page > 0, do: [page: page], else: [])
  end

  defp page(p) when is_binary(p) do
    case Integer.parse(p) do
      {n, ""} when n >= 0 -> min(n, 10_000)
      _ -> 0
    end
  end

  defp page(_), do: 0

  defp ignored(params), do: Enum.filter(@unsupported, &Map.has_key?(params, &1))
end
