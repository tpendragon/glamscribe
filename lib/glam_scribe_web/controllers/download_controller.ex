defmodule GlamScribeWeb.DownloadController do
  @moduledoc """
  Public downloads (no auth, CORS-enabled; documented at `/data`):

      GET /items/:id/pages.jsonl              glam_scribe.page/2 records, one per finished page
      GET /items/:id/text.txt                 reading text, page by page
      GET /items/:id/annotations.json         W3C AnnotationCollection of the OCR
      GET /items/:id/alto.zip                 ALTO 4 XML, one file per page with text
      GET /items/:id/hocr.zip                 hOCR 1.2, one file per page with text
                                              (both GlamScribe.Export.PageZip)
      GET /collections/:slug/pages.jsonl      every finished page of a collection
      GET /collections/:slug/pages.jsonl.gz   the same, gzipped

  Per-item responses carry ETag / Last-Modified and answer 304s
  (`GlamScribeWeb.Freshness`); they are built in memory from queries that
  finish (and return their connection) before the response is sent.

  The ALTO and hOCR zips are written to a scratch file (page by page, in batches) and
  sent from disk like the collection downloads, holding a
  `GlamScribeWeb.DownloadLimiter` slot; its ETag comes from the records'
  fingerprint (`GlamScribe.Dataset.records_fingerprint/1`), so a 304 needs
  no building.

  Collection downloads are pre-generated files (`GlamScribe.CollectionExports`)
  sent with `send_file` — ETag from the file's SHA-256, Last-Modified from
  its generation time, byte ranges — at most a few at a time per client
  (`GlamScribeWeb.DownloadLimiter`, `429` beyond that). Until a collection's
  first export exists the answer is `202` with `Retry-After`.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.{CollectionExports, Collections, Dataset, Library, ResponseCache}
  alias GlamScribe.Export.PageZip
  alias GlamScribe.IIIF.Annotations
  alias GlamScribeWeb.{ClientIP, DataLinks, DownloadLimiter, FileResponse, Freshness}

  @jsonl "application/x-ndjson"
  @anno ~s(application/ld+json; profile="http://www.w3.org/ns/anno.jsonld")

  def pages(conn, %{"id" => id}) do
    with_item(conn, id, fn fresh ->
      body = id |> Dataset.item_records() |> Enum.map_join(&(Jason.encode!(&1) <> "\n"))

      conn
      |> put_resp_content_type(@jsonl, "utf-8")
      |> disposition("attachment", "#{id}.jsonl")
      |> Freshness.send_fresh(body, fresh.last_modified)
    end)
  end

  def text(conn, %{"id" => id}) do
    with_item(conn, id, fn fresh ->
      conn
      |> put_resp_content_type("text/plain", "utf-8")
      |> disposition("attachment", "#{id}.txt")
      |> Freshness.send_fresh(Library.item_text(id), fresh.last_modified)
    end)
  end

  def annotations(conn, %{"id" => id}) do
    with_item(conn, id, fn fresh ->
      label = "OCR of #{fresh.item.label || id} (GlamScribe)"

      settled? = ResponseCache.settled?(fresh.last_modified)

      body =
        ResponseCache.fetch({:annotations, id}, {fresh.last_modified, fresh.pages}, fn ->
          {if(settled?, do: :cache, else: :nocache),
           DataLinks.annotations(id)
           |> Annotations.collection(label, DataLinks.iiif_base(id), Dataset.item_records(id))
           |> Jason.encode!()}
        end)

      conn
      |> put_resp_content_type(@anno, nil)
      |> disposition("attachment", "#{id}.annotations.json")
      |> Freshness.send_fresh(body, fresh.last_modified)
    end)
  end

  # bumped when the format's output (GlamScribe.Export.Alto / .Hocr, or the
  # shared GlamScribe.Export.Layout) changes
  @zip_revs %{alto: 1, hocr: 1}

  def alto_zip(conn, %{"id" => id}), do: page_zip(conn, id, :alto)
  def hocr_zip(conn, %{"id" => id}), do: page_zip(conn, id, :hocr)

  defp page_zip(conn, id, format) do
    with_item(conn, id, fn fresh ->
      fingerprint = Dataset.records_fingerprint([id])
      etag = ~s("#{format}#{@zip_revs[format]}-#{binary_part(fingerprint, 0, 32)}")

      conn =
        conn
        |> put_resp_content_type("application/zip", nil)
        |> disposition("attachment", "#{id}.#{format}.zip")
        |> Freshness.put_validators(etag, fresh.last_modified, "public, max-age=60")

      if Freshness.not_modified?(conn, etag, fresh.last_modified) do
        send_resp(conn, 304, "")
      else
        case DownloadLimiter.with_slot(ClientIP.get(conn), fn ->
               send_page_zip(conn, id, format, etag)
             end) do
          {:ok, conn} -> conn
          {:error, _full} -> too_many(conn)
        end
      end
    end)
  end

  defp send_page_zip(conn, id, format, etag) do
    dir = Path.join(System.tmp_dir!(), "glam_scribe_#{format}")
    File.mkdir_p!(dir)
    safe = String.replace(id, ~r/[^A-Za-z0-9._-]/, "_")
    path = Path.join(dir, "#{safe}-#{System.unique_integer([:positive])}.zip")

    try do
      {:ok, _pages} = PageZip.write(id, path, format)
      FileResponse.send(conn, path, File.stat!(path).size, etag)
    after
      File.rm(path)
    end
  end

  def collection_pages(conn, %{"slug" => slug}), do: collection_export(conn, slug, :jsonl)
  def collection_pages_gz(conn, %{"slug" => slug}), do: collection_export(conn, slug, :gz)

  @doc "Every finished page of an approved institution's items (`GlamScribe.CollectionExports`)."
  def institution_pages(conn, %{"domain" => d}), do: institution_export(conn, d, :jsonl)
  def institution_pages_gz(conn, %{"domain" => d}), do: institution_export(conn, d, :gz)

  defp institution_export(conn, domain, format) do
    case GlamScribe.Institutions.get_public(domain) do
      nil -> not_found(conn)
      institution -> serve_export(conn, institution, institution.domain, format)
    end
  end

  # Served from a pre-generated file (GlamScribe.CollectionExports): one
  # short query for the collection, then only the disk, so however slowly
  # the client reads, no database connection is held.
  defp collection_export(conn, slug, format) do
    case Collections.get_by_slug(slug) do
      nil ->
        not_found(conn)

      collection ->
        serve_export(conn, collection, slug, format)
    end
  end

  # a collection's or institution's export, named `name` for the download
  defp serve_export(conn, owner, name, format) do
    case {CollectionExports.holder(owner), replayed?(conn)} do
      # another machine has the file: Fly's proxy re-sends the request there
      {{:elsewhere, machine}, false} ->
        conn |> put_resp_header("fly-replay", "instance=#{machine}") |> send_resp(307, "")

      _ ->
        case CollectionExports.current(owner) do
          {:ok, export} -> send_export(conn, name, export, format)
          :none -> export_pending(conn, owner)
        end
    end
  end

  # a request Fly already replayed isn't sent on again (no loops)
  defp replayed?(conn), do: get_req_header(conn, "fly-replay-src") != []

  # The export is stored gzipped only (GlamScribe.CollectionExports). A
  # `.jsonl` download is that file with `Content-Encoding: gzip` when the
  # client accepts it (ranges over the gzipped bytes), else decompressed as
  # it's sent; each representation has its own ETag.
  defp send_export(conn, slug, export, format) do
    gzip? = format == :gz or FileResponse.gzip_ok?(conn)
    sha = if gzip?, do: export.gz.sha256, else: export.jsonl.sha256
    etag = ~s("#{binary_part(sha, 0, 32)}")

    {type, charset, filename} =
      case format do
        :jsonl -> {@jsonl, "utf-8", "#{slug}.jsonl"}
        :gz -> {"application/gzip", nil, "#{slug}.jsonl.gz"}
      end

    conn =
      conn
      |> put_resp_content_type(type, charset)
      |> disposition("attachment", filename)
      |> put_resp_header("x-records", to_string(export.records))
      |> Freshness.put_validators(etag, export.generated_at, "public, max-age=300")
      |> then(fn conn ->
        if format == :jsonl, do: put_resp_header(conn, "vary", "accept-encoding"), else: conn
      end)
      |> then(fn conn ->
        if format == :jsonl and gzip?,
          do: put_resp_header(conn, "content-encoding", "gzip"),
          else: conn
      end)

    if Freshness.not_modified?(conn, etag, export.generated_at) do
      send_resp(conn, 304, "")
    else
      case DownloadLimiter.with_slot(ClientIP.get(conn), fn ->
             if gzip?,
               do: FileResponse.send(conn, export.gz.path, export.gz.bytes, etag),
               else: FileResponse.send_gunzipped(conn, export.gz.path, export.jsonl.bytes)
           end) do
        {:ok, conn} -> conn
        {:error, _full} -> too_many(conn)
      end
    end
  end

  @retry_after 30

  defp export_pending(conn, owner) do
    CollectionExports.request_now(owner)

    conn
    |> put_resp_header("retry-after", to_string(@retry_after))
    |> put_resp_header("cache-control", "no-store")
    |> put_status(202)
    |> json(%{
      status: "generating",
      message: "This download is being prepared; try again shortly.",
      retry_after: @retry_after
    })
  end

  defp too_many(conn) do
    conn
    |> delete_resp_header("content-disposition")
    |> delete_resp_header("etag")
    |> delete_resp_header("last-modified")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> put_resp_header("retry-after", "10")
    |> put_status(429)
    |> json(%{error: "too_many_downloads"})
  end

  def preflight(conn, _params), do: GlamScribeWeb.Plugs.CORS.preflight(conn)

  # ---- helpers ---------------------------------------------------------------

  @doc false
  def with_item(conn, id, fun) do
    case Dataset.item_freshness(id) do
      nil -> not_found(conn)
      fresh -> fun.(fresh)
    end
  end

  @doc false
  def not_found(conn) do
    conn |> put_status(404) |> json(%{error: "not_found"})
  end

  @doc false
  def disposition(conn, kind, filename) do
    safe = String.replace(filename, ~r/[^A-Za-z0-9._-]/, "_")
    put_resp_header(conn, "content-disposition", ~s(#{kind}; filename="#{safe}"))
  end
end
