defmodule OcrRunnerWeb.DownloadController do
  @moduledoc """
  Public downloads (no auth, CORS-enabled; documented at `/data`):

      GET /items/:id/pages.jsonl              ocr_runner.page/2 records, one per finished page
      GET /items/:id/text.txt                 reading text, page by page
      GET /items/:id/annotations.json         W3C AnnotationCollection of the OCR
      GET /collections/:slug/pages.jsonl      every finished page of a collection, streamed

  Per-item responses carry ETag / Last-Modified and answer 304s
  (`OcrRunnerWeb.Freshness`).
  """
  use OcrRunnerWeb, :controller

  alias OcrRunner.{Dataset, Library, Repo}
  alias OcrRunner.IIIF.Annotations
  alias OcrRunnerWeb.{DataLinks, Freshness}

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
      label = "OCR of #{fresh.item.label || id}"

      body =
        DataLinks.annotations(id)
        |> Annotations.collection(label, DataLinks.iiif_base(id), Dataset.item_records(id))
        |> Jason.encode!()

      conn
      |> put_resp_content_type(@anno, nil)
      |> disposition("attachment", "#{id}.annotations.json")
      |> Freshness.send_fresh(body, fresh.last_modified)
    end)
  end

  def collection_pages(conn, %{"slug" => slug}) do
    # TODO(integrator, collections): Dataset.collection_item_ids/1 is a stub
    # until the collections tables land; wire it to collection_items.
    case Dataset.collection_item_ids(slug) do
      {:ok, item_ids} -> stream_pages(conn, "#{slug}.jsonl", item_ids)
      :error -> not_found(conn)
    end
  end

  @doc """
  Stream `ocr_runner.page/2` records for every finished page of `item_ids`
  as a chunked JSON Lines download, from one `Repo.stream/2` inside a
  transaction (no timeout: big collections take a while).
  """
  def stream_pages(conn, filename, item_ids) do
    conn =
      conn
      |> put_resp_content_type(@jsonl, "utf-8")
      |> disposition("attachment", filename)
      |> put_resp_header("cache-control", "public, max-age=300")
      |> send_chunked(200)

    {:ok, conn} =
      Repo.transaction(
        fn ->
          item_ids
          |> Dataset.stream_records()
          |> Stream.map(&(Jason.encode!(&1) <> "\n"))
          |> Stream.chunk_every(100)
          |> Enum.reduce_while(conn, fn lines, conn ->
            case chunk(conn, lines) do
              {:ok, conn} -> {:cont, conn}
              {:error, :closed} -> {:halt, conn}
            end
          end)
        end,
        timeout: :infinity
      )

    conn
  end

  def preflight(conn, _params), do: OcrRunnerWeb.Plugs.CORS.preflight(conn)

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
