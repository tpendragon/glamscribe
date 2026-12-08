defmodule GlamScribeWeb.IIIFController do
  @moduledoc """
  IIIF Presentation 3 documents for items, with the OCR as annotations:

      GET /iiif/items/:id/manifest.json                     forked manifest (GlamScribe.IIIF.Fork)
      GET /iiif/items/:id/canvas/:n/annotations.json        canvas n's supplementing AnnotationPage
      GET /iiif/items/:id/canvas/:n/text.txt                canvas n's text (empty until it's read)
      GET /iiif/items/:id/canvas/:n/alto.xml                canvas n's OCR as ALTO 4 XML
                                                            (GlamScribe.Export.Alto; an empty
                                                            page until it's read)
      GET /iiif/items/:id/canvas/:n/hocr.html               canvas n's OCR as hOCR 1.2
                                                            (GlamScribe.Export.Hocr; likewise)
      GET /iiif/items/:id/transcription.json                the OCR as an AnnotationCollection on
                                                            the *source* manifest's canvases
      GET /iiif/items/:id/transcription/canvas/:n/annotations.json
                                                            canvas n's page of it (next/prev link
                                                            the finished canvases)

  The source manifest is the one stored at ingest
  (`GlamScribe.IIIF.ManifestStore`; fetched once for older items); if there
  is none the canvases are rebuilt from the stored pages. Built manifests
  are kept in `GlamScribe.ResponseCache`, keyed by the item's freshness and
  the source manifest's version.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.{Dataset, Library, ResponseCache}
  alias GlamScribe.Export.{Alto, Hocr}
  alias GlamScribe.IIIF.{Annotations, Fork, ManifestStore, Transcription}
  alias GlamScribeWeb.{DataLinks, DownloadController, Freshness}

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")

  def manifest(conn, %{"id" => id}) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      version = {fresh.last_modified, fresh.pages, ManifestStore.version(id)}

      settled? = ResponseCache.settled?(fresh.last_modified)

      body =
        ResponseCache.fetch({:manifest, id}, version, fn ->
          {cache, body} = build_manifest(item)
          {if(settled?, do: cache, else: :nocache), body}
        end)

      conn
      |> put_resp_content_type(@iiif, nil)
      |> DownloadController.disposition("inline", "#{id}.manifest.json")
      |> Freshness.send_fresh(body, fresh.last_modified)
    end)
  end

  # Built from the stored source manifest; without one (not fetchable right
  # now) from the stored pages, and not cached, so a later request retries.
  defp build_manifest(item) do
    # attribution in the fork
    item = GlamScribe.Repo.preload(item, :institution)

    {source, cache} =
      case ManifestStore.source_json(item) do
        {:ok, json} -> {json, :cache}
        {:error, _} -> {nil, :nocache}
      end

    body =
      source
      |> Fork.build(
        item,
        Library.list_page_summaries(item.id),
        Dataset.item_records(item.id),
        DataLinks.fork_urls(item.id)
      )
      |> Jason.encode!()

    {cache, body}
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

  # a canvas's `rendering`: what Clover shows as the page's transcript
  def canvas_text(conn, %{"id" => id, "n" => n}) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      with {index, ""} when index >= 0 <- Integer.parse(n),
           {:ok, record} <- Dataset.canvas_record(item, index) do
        conn
        |> put_resp_content_type("text/plain", "utf-8")
        |> DownloadController.disposition("inline", "#{id}.canvas-#{index}.txt")
        |> Freshness.send_fresh((record && record["text"]) || "", fresh.last_modified)
      else
        _ -> DownloadController.not_found(conn)
      end
    end)
  end

  # a canvas's `seeAlso`: the OCR as ALTO XML for repository software
  def canvas_alto(conn, params),
    do: canvas_export(conn, params, "application/xml", "alto.xml", &Alto.document/2)

  # ... and as hOCR. Served as text/html, not hOCR's own text/vnd.hocr+html
  # (the `format` of the seeAlso link): hOCR is HTML, browsers show it
  # rather than download or show it as source, and ingest tools read the
  # bytes whatever the type.
  def canvas_hocr(conn, params),
    do: canvas_export(conn, params, "text/html", "hocr.html", &Hocr.document/2)

  defp canvas_export(conn, %{"id" => id, "n" => n}, type, suffix, document) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      with {index, ""} when index >= 0 <- Integer.parse(n),
           {:ok, record} <- Dataset.canvas_record(item, index) do
        conn
        |> put_resp_content_type(type, "utf-8")
        |> DownloadController.disposition("inline", "#{id}.canvas-#{index}.#{suffix}")
        |> Freshness.send_fresh(document.(record, canvas_index: index), fresh.last_modified)
      else
        _ -> DownloadController.not_found(conn)
      end
    end)
  end

  # The OCR on the source manifest's canvases, in place: for viewers that
  # show the original manifest and add our annotations to it.
  def transcription(conn, %{"id" => id}) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      conn
      |> put_resp_content_type(@iiif, nil)
      |> DownloadController.disposition("inline", "#{id}.transcription.json")
      |> Freshness.send_fresh(Transcription.collection_json(item, fresh), fresh.last_modified)
    end)
  end

  def transcription_page(conn, %{"id" => id, "n" => n}) do
    DownloadController.with_item(conn, id, fn %{item: item} = fresh ->
      with {index, ""} when index >= 0 <- Integer.parse(n),
           {:ok, source_canvas, record} <- Dataset.canvas_source_record(item, index) do
        body =
          id
          |> DataLinks.iiif_base()
          |> Annotations.transcription_page(
            index,
            source_canvas,
            record,
            Dataset.done_neighbours(id, index)
          )
          |> Jason.encode!()

        conn
        |> put_resp_content_type(@iiif, nil)
        |> DownloadController.disposition("inline", "#{id}.transcription-#{index}.json")
        |> Freshness.send_fresh(body, fresh.last_modified)
      else
        _ -> DownloadController.not_found(conn)
      end
    end)
  end
end
