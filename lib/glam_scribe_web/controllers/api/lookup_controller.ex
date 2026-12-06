defmodule GlamScribeWeb.Api.LookupController do
  @moduledoc """
  "Do you have OCR for this manifest?", for viewer plugins and browser
  extensions. Public, no token, readable from any origin (CORS), per-IP
  rate limited (`GlamScribeWeb.Plugs.RateLimit`).

      GET /api/v1/lookup?manifest=<source manifest URL>   -> 200 | 304 | 400 | 404 | 429

  Spellings of the same URL match (`GlamScribe.ManifestLookup.candidates/1`),
  and so does our own forked manifest URL.

      200 {"manifest": the source manifest URL, as we ingested it,
           "item": {"id", "label", "url" (its page here), "status",
                    "pages": {"total": n, "done": n}},
           "iiif": {"transcription": an AnnotationCollection of the OCR whose
                                     annotations target the *source* manifest's
                                     canvases: add it to the viewer as it is,
                    "manifest": our Presentation 3 manifest (a fork), OCR included,
                    "annotations": an AnnotationCollection on the fork's canvases,
                    "search": {"v1", "v2"}: IIIF Content Search, hits on the fork's canvases,
                    "source_search": {"v1", "v2"}: the same, hits on the source's canvases},
           "text": the item's plain text, "jsonl": its page records,
           "canvases": [{"index": n,
                         "id": the source manifest's canvas id,
                         "label",
                         "done": whether it has been read,
                         "transcription": its AnnotationPage, on `id`,
                         "target": our forked canvas id,
                         "annotations": its AnnotationPage on `target`,
                         "text": its plain text}]}
          With ETag / Last-Modified (the item's newest finished page);
          `max-age=60`.

      400 {"error": "invalid_manifest"}   (missing, or not an http(s) URL)
      404 {"error": "not_found",
           "request": {"url": POST here to ask for it to be read,
                       "body": {"url": the manifest}},
           "requested": nil | {"status", "status_url"}  (an open request)}
          `max-age=60`, so a client polling a page of manifests is cheap.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.{Dataset, Library, ManifestLookup}
  alias GlamScribe.IIIF.Annotations
  alias GlamScribeWeb.{DataLinks, Freshness, Plugs.CORS}

  def show(conn, params) do
    case ManifestLookup.parse(params["manifest"]) do
      {:ok, url} ->
        found(conn, url)

      {:error, :invalid} ->
        conn |> put_status(:bad_request) |> json(%{error: "invalid_manifest"})
    end
  end

  defp found(conn, url) do
    with %{} = item <- ManifestLookup.find_item(url, GlamScribeWeb.Endpoint.url()),
         %{} = fresh <- Dataset.item_freshness(item.id) do
      body = item |> present(Library.list_page_summaries(item.id)) |> Jason.encode!()

      conn
      |> put_resp_content_type("application/json")
      |> Freshness.send_fresh(body, fresh.last_modified)
    else
      nil -> not_found(conn, url)
    end
  end

  def preflight(conn, _params), do: CORS.preflight(conn)

  defp not_found(conn, url) do
    requested =
      case ManifestLookup.latest_request(url) do
        nil ->
          nil

        req ->
          %{status: req.status, status_url: url(~p"/api/v1/manifest_requests/#{req.public_id}")}
      end

    conn
    |> put_resp_header("cache-control", "public, max-age=60")
    |> put_status(:not_found)
    |> json(%{
      error: "not_found",
      request: %{url: url(~p"/api/v1/manifest_requests"), body: %{url: url}},
      requested: requested
    })
  end

  defp present(item, pages) do
    base = DataLinks.iiif_base(item.id)

    %{
      manifest: item.manifest_url,
      item: %{
        id: item.id,
        label: item.label,
        url: url(~p"/items/#{item.id}"),
        status: item.status,
        pages: %{total: length(pages), done: Enum.count(pages, &(&1.status == "done"))}
      },
      iiif: %{
        transcription: DataLinks.transcription(item.id),
        manifest: DataLinks.manifest(item.id),
        annotations: DataLinks.annotations(item.id),
        search: DataLinks.search(item.id),
        source_search: DataLinks.source_search(item.manifest_url)
      },
      text: url(~p"/items/#{item.id}/text.txt"),
      jsonl: url(~p"/items/#{item.id}/pages.jsonl"),
      canvases:
        Enum.map(pages, fn p ->
          %{
            index: p.canvas_index,
            id: p.canvas_id,
            label: p.label,
            done: p.status == "done",
            transcription: Annotations.transcription_page_id(base, p.canvas_index),
            target: Annotations.canvas_id(base, p.canvas_index),
            annotations: Annotations.page_id(base, p.canvas_index),
            text: Annotations.text_id(base, p.canvas_index)
          }
        end)
    }
  end
end
