defmodule GlamScribeWeb.SourceAnnotationsController do
  @moduledoc """
  Our OCR addressed by the *source* manifest's own ids, so a manifest's
  publisher can reference it without asking us first: if we have read the
  canvas, its OCR shows; if not, nothing happens.

      GET /iiif/annotations?canvas=<source canvas id>
          an AnnotationPage whose annotations target that canvas, `partOf`
          the item's transcription, without `next`/`prev`; or, when we
          haven't read it (or don't know it), an empty AnnotationPage. Always
          200, never 404: Clover drops all of a canvas's annotations, the
          publisher's own included, when one referenced page fails to load.

      GET /iiif/transcription?manifest=<source manifest URL>
          the item's AnnotationCollection (`/iiif/items/:id/transcription.json`,
          named in `Content-Location`), its pages linked by `next`; or an
          empty AnnotationCollection (`total: 0`) for a manifest we don't
          have. Spellings of the URL match as for `/api/v1/lookup`.

  `?canvas=` also takes `&manifest=<source manifest URL>`, the manifest the
  canvas belongs to (ignored if it isn't a URL): then a viewer asking for a
  canvas we haven't read asks for its manifest to be read
  (`GlamScribe.ViewerDemand`; for Figgy the canvas id names its manifest,
  so it isn't needed). So does a viewer asking `?manifest=` for a manifest
  we don't have. A viewer is a browser fetching from another website: an
  `Origin` other than ours, with `Sec-Fetch-Mode: cors`, which a page can't
  forge. Crawlers and harvesters that follow a manifest's references don't
  send them, so they don't request a library's whole catalogue.

  Both: a missing or invalid parameter is a 400. A canvas is one query on a
  partial index; a manifest is the lookup plus the cached collection
  (`GlamScribe.IIIF.Transcription.collection_json/2`). ETags, `max-age=60`.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.{Dataset, ManifestLookup, ViewerDemand}
  alias GlamScribe.IIIF.Transcription
  alias GlamScribeWeb.{DataLinks, Freshness}

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")
  @max_length 2048

  def canvas(conn, %{"canvas" => canvas} = params)
      when is_binary(canvas) and canvas != "" and byte_size(canvas) <= @max_length do
    # the address it was asked for, as the manifest references it
    query = Enum.filter([canvas: canvas, manifest: params["manifest"]], &is_binary(elem(&1, 1)))
    page_id = url(~p"/iiif/annotations?#{query}")

    conn = put_resp_content_type(conn, @iiif, nil)

    case ManifestLookup.find_done_page(canvas) do
      {item, page} ->
        body = item |> Transcription.canvas_page(page, page_id) |> Jason.encode!()
        Freshness.send_fresh(conn, body, latest(item.updated_at, page.updated_at))

      nil ->
        conn
        |> note_demand(canvas_manifest(canvas, params["manifest"]))
        |> Freshness.send_etagged(page_id |> Transcription.empty_page() |> Jason.encode!())
    end
  end

  def canvas(conn, _params), do: bad_request(conn, "invalid_canvas")

  def manifest(conn, params) do
    case ManifestLookup.parse(params["manifest"]) do
      {:ok, url} -> transcription(conn, url)
      {:error, :invalid} -> bad_request(conn, "invalid_manifest")
    end
  end

  defp transcription(conn, url) do
    conn = put_resp_content_type(conn, @iiif, nil)

    with %{} = item <- ManifestLookup.find_item(url, GlamScribeWeb.Endpoint.url()),
         %{} = fresh <- Dataset.item_freshness(item.id) do
      conn
      |> put_resp_header("content-location", DataLinks.transcription(item.id))
      |> Freshness.send_fresh(Transcription.collection_json(item, fresh), fresh.last_modified)
    else
      nil ->
        id = url(~p"/iiif/transcription?#{[manifest: url]}")

        conn
        |> note_demand(url)
        |> Freshness.send_etagged(id |> Transcription.empty_collection() |> Jason.encode!())
    end
  end

  # the manifest a canvas belongs to: as the reference says, else as a
  # Figgy canvas id says, else unknown
  defp canvas_manifest(canvas, manifest) do
    case ManifestLookup.parse(manifest) do
      {:ok, url} -> url
      {:error, :invalid} -> ViewerDemand.manifest_for_canvas(canvas)
    end
  end

  defp note_demand(conn, nil), do: conn

  defp note_demand(conn, manifest) do
    with origin when is_binary(origin) <- viewer_origin(conn),
         do: ViewerDemand.note(manifest, origin)

    conn
  end

  # A browser's cross-origin fetch from another website: its origin, else nil.
  defp viewer_origin(conn) do
    own = URI.parse(GlamScribeWeb.Endpoint.url()).host

    with [origin] <- get_req_header(conn, "origin"),
         ["cors"] <- get_req_header(conn, "sec-fetch-mode"),
         %URI{scheme: scheme, host: host}
         when scheme in ["http", "https"] and host not in [nil, ""] <-
           URI.parse(origin),
         true <- host != own do
      origin
    else
      _ -> nil
    end
  end

  defp bad_request(conn, error), do: conn |> put_status(:bad_request) |> json(%{error: error})

  defp latest(a, b), do: if(NaiveDateTime.compare(a, b) == :lt, do: b, else: a)
end
