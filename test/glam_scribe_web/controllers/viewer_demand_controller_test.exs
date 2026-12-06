defmodule GlamScribeWeb.ViewerDemandControllerTest do
  # ViewerDemand's table and the response cache are global
  use GlamScribeWeb.ConnCase, async: false
  use Oban.Testing, repo: GlamScribe.Repo

  import Ecto.Query
  import GlamScribe.DatasetFixtures

  alias GlamScribe.{Institutions, Repo, ResponseCache, ViewerDemand}
  alias GlamScribe.Library.ManifestRequest
  alias GlamScribe.Workers.IngestRequest

  # an approved library's book
  @book "https://iiif.library.example.edu/books/1a2b3c4d/manifest"
  @book_canvas "https://iiif.library.example.edu/books/1a2b3c4d/canvas/p1"
  @yale "https://collections.library.yale.edu/manifests/2002826"
  @yale_canvas "https://collections.library.yale.edu/manifests/oid/2002826/canvas/1"

  setup do
    ViewerDemand.clear()
    ResponseCache.clear()
    Institutions.ensure_approved("example.edu", "test")
    # a website of its own per test: the per-site limit is global
    %{origin: "https://viewer#{System.unique_integer([:positive])}.example.edu"}
  end

  defp from_viewer(origin) do
    build_conn()
    |> put_req_header("origin", origin)
    |> put_req_header("sec-fetch-mode", "cors")
  end

  defp canvas(conn, params), do: get(conn, ~p"/iiif/annotations?#{params}")
  defp requests, do: Repo.all(from r in ManifestRequest, order_by: r.id, preload: :institution)

  test "a viewer asking for an unread canvas queues its manifest (approved library)", %{
    origin: origin
  } do
    page =
      origin
      |> from_viewer()
      |> canvas(canvas: @book_canvas, manifest: @book)
      |> json_response(200)

    assert page["items"] == []

    assert [req] = requests()
    assert req.url == @book
    assert req.institution.status == "approved"
    assert req.note =~ origin
    assert_enqueued(worker: IngestRequest, args: %{request_id: req.id})
  end

  test "without &manifest= nothing is asked; an unapproved library's request waits", %{
    origin: origin
  } do
    _ = origin |> from_viewer() |> canvas(canvas: @yale_canvas)
    assert requests() == []

    page =
      origin
      |> from_viewer()
      |> canvas(canvas: @yale_canvas, manifest: @yale)
      |> json_response(200)

    # the page's id is the address it was asked for, manifest included
    assert URI.decode_query(URI.parse(page["id"]).query) == %{
             "canvas" => @yale_canvas,
             "manifest" => @yale
           }

    assert [req] = requests()
    assert req.url == @yale
    assert req.status == "pending"
    assert req.institution.status == "pending"
    refute_enqueued(worker: IngestRequest)
  end

  test "an invalid &manifest= is ignored, and nothing is asked", %{origin: origin} do
    page =
      origin
      |> from_viewer()
      |> canvas(canvas: @book_canvas, manifest: "nope")
      |> json_response(200)

    assert page["items"] == []
    assert requests() == []
  end

  test "requests without a browser's cross-origin headers don't ask", %{origin: origin} do
    _ = build_conn() |> canvas(canvas: @book_canvas, manifest: @book)

    _ =
      build_conn()
      |> put_req_header("origin", origin)
      |> canvas(canvas: @book_canvas, manifest: @book)

    _ =
      build_conn()
      |> put_req_header("sec-fetch-mode", "cors")
      |> canvas(canvas: @book_canvas, manifest: @book)

    _ = from_viewer("null") |> canvas(canvas: @book_canvas, manifest: @book)
    _ = from_viewer(GlamScribeWeb.Endpoint.url()) |> canvas(canvas: @book_canvas, manifest: @book)

    assert requests() == []
  end

  test "many page turns make one request, also once this machine forgets", %{origin: origin} do
    for _ <- 1..5, do: origin |> from_viewer() |> canvas(canvas: @book_canvas, manifest: @book)
    ViewerDemand.clear()

    _ =
      "https://other.example.edu"
      |> from_viewer()
      |> canvas(canvas: @book_canvas, manifest: @book)

    assert [_] = requests()
  end

  test "a manifest we have as an item isn't requested for its unread canvases", %{
    origin: origin
  } do
    item = insert_item()

    _ =
      origin |> from_viewer() |> canvas(canvas: v2_url() <> "/canvas/unread", manifest: v2_url())

    assert requests() == []
    assert item.manifest_url == v2_url()
  end

  test "a failed or rejected request isn't made again", %{origin: origin} do
    {:ok, req} = GlamScribe.ManifestRequests.create(%{"url" => @yale}, ip: "192.0.2.9")
    req |> Ecto.Changeset.change(status: "rejected") |> Repo.update!()

    _ = origin |> from_viewer() |> canvas(canvas: @yale_canvas, manifest: @yale)
    assert [%{status: "rejected"}] = requests()
  end

  test "a viewer asking ?manifest= for one we don't have requests it", %{origin: origin} do
    body =
      origin
      |> from_viewer()
      |> get(~p"/iiif/transcription?#{[manifest: @book]}")
      |> json_response(200)

    assert body["total"] == 0
    assert [%{url: @book}] = requests()
  end

  test "each website has its own hourly limit", %{origin: origin} do
    config = Application.get_env(:glam_scribe, GlamScribe.ManifestRequests, [])

    Application.put_env(
      :glam_scribe,
      GlamScribe.ManifestRequests,
      Keyword.put(config, :viewer_per_origin_per_hour, 1)
    )

    on_exit(fn -> Application.put_env(:glam_scribe, GlamScribe.ManifestRequests, config) end)

    other = String.replace(@book, "1a2b3c4d", "9f8e7d6c")
    other_canvas = String.replace(@book_canvas, "1a2b3c4d", "9f8e7d6c")

    _ = origin |> from_viewer() |> canvas(canvas: @book_canvas, manifest: @book)
    _ = origin |> from_viewer() |> canvas(canvas: other_canvas, manifest: other)
    assert [%{url: @book}] = requests()

    # the limit is the site's, not the reader's
    _ = (origin <> "x") |> from_viewer() |> canvas(canvas: other_canvas, manifest: other)
    assert [_, %{url: ^other}] = requests()
  end

  test "a read canvas doesn't ask", %{origin: origin} do
    item = insert_item()
    [p0, _] = insert_pages(item)
    page = origin |> from_viewer() |> canvas(canvas: p0.canvas_id) |> json_response(200)
    assert page["items"] != []
    assert requests() == []
  end
end
