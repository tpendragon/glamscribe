defmodule OcrRunnerWeb.IIIFController do
  @moduledoc """
  IIIF Presentation 3 documents for items, with the OCR as annotations:

      GET /iiif/items/:id/manifest.json                     forked manifest (OcrRunner.IIIF.Fork)
      GET /iiif/items/:id/canvas/:n/annotations.json        canvas n's supplementing AnnotationPage

  The source manifest comes from `OcrRunner.IIIF.ManifestCache` (TTL'd);
  if it can't be fetched the canvases are rebuilt from the stored pages.
  """
  use OcrRunnerWeb, :controller

  alias OcrRunner.{Dataset, Library}
  alias OcrRunner.IIIF.{Annotations, Fork, ManifestCache}
  alias OcrRunnerWeb.{DataLinks, DownloadController, Freshness}

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")

  def manifest(conn, %{"id" => id}) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      source =
        case ManifestCache.fetch(item.manifest_url) do
          {:ok, json} -> json
          {:error, _} -> nil
        end

      body =
        source
        |> Fork.build(
          item,
          Library.list_page_summaries(id),
          Dataset.item_records(id),
          DataLinks.fork_urls(id)
        )
        |> Jason.encode!()

      conn
      |> put_resp_content_type(@iiif, nil)
      |> DownloadController.disposition("inline", "#{id}.manifest.json")
      |> Freshness.send_fresh(body, fresh.last_modified)
    end)
  end

  def canvas_annotations(conn, %{"id" => id, "n" => n}) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      with {index, ""} when index >= 0 <- Integer.parse(n),
           {:ok, record} <- Dataset.canvas_record(item, index) do
        body =
          id
          |> DataLinks.iiif_base()
          |> Annotations.annotation_page(index, record, context: true)
          |> Jason.encode!()

        conn
        |> put_resp_content_type(@iiif, nil)
        |> DownloadController.disposition("inline", "#{id}.canvas-#{index}.annotations.json")
        |> Freshness.send_fresh(body, fresh.last_modified)
      else
        _ -> DownloadController.not_found(conn)
      end
    end)
  end
end
