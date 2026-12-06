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

  Both: a missing or invalid parameter is a 400. A canvas is one query on a
  partial index; a manifest is the lookup plus the cached collection
  (`GlamScribe.IIIF.Transcription.collection_json/2`). ETags, `max-age=60`.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.{Dataset, ManifestLookup}
  alias GlamScribe.IIIF.Transcription
  alias GlamScribeWeb.{DataLinks, Freshness}

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")
  @max_length 2048

  def canvas(conn, %{"canvas" => canvas})
      when is_binary(canvas) and canvas != "" and byte_size(canvas) <= @max_length do
    page_id = url(~p"/iiif/annotations?#{[canvas: canvas]}")
    conn = put_resp_content_type(conn, @iiif, nil)

    case ManifestLookup.find_done_page(canvas) do
      {item, page} ->
        body = item |> Transcription.canvas_page(page, page_id) |> Jason.encode!()
        Freshness.send_fresh(conn, body, latest(item.updated_at, page.updated_at))

      nil ->
        Freshness.send_etagged(conn, page_id |> Transcription.empty_page() |> Jason.encode!())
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
        Freshness.send_etagged(conn, id |> Transcription.empty_collection() |> Jason.encode!())
    end
  end

  defp bad_request(conn, error), do: conn |> put_status(:bad_request) |> json(%{error: error})

  defp latest(a, b), do: if(NaiveDateTime.compare(a, b) == :lt, do: b, else: a)
end
