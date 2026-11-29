defmodule OcrRunnerWeb.DownloadControllerTest do
  # app env (collection resolver) and the global Req stub: not async
  use OcrRunnerWeb.ConnCase, async: false
  use OcrRunner.HTTPStub

  import OcrRunner.DatasetFixtures

  alias OcrRunner.{JSONSchema, Repo}
  alias OcrRunner.IIIF.ManifestCache
  alias OcrRunner.Library.Page
  alias OcrRunnerWeb.DownloadController

  doctest OcrRunnerWeb.Freshness
  doctest OcrRunnerWeb.DataLinks

  @schema "../../../priv/static/schema/ocr_runner.page.v2.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  setup do
    ManifestCache.clear()
    item = insert_item()
    insert_pages(item)
    %{item: item, id: item.id}
  end

  defp cors?(conn), do: get_resp_header(conn, "access-control-allow-origin") == ["*"]
  defp header(conn, h), do: conn |> get_resp_header(h) |> List.first()

  defp assert_conditional(path) do
    conn = get(build_conn(), path)
    assert conn.status == 200
    etag = header(conn, "etag")
    last_modified = header(conn, "last-modified")
    assert etag =~ ~r/^"[A-Za-z0-9_-]+"$/
    assert last_modified =~ ~r/GMT$/
    assert header(conn, "cache-control") =~ "public"

    # same ETag (also in a list, also weak) → 304 with an empty body
    for inm <- [etag, ~s("nope", #{etag}), "W/" <> etag, "*"] do
      c = build_conn() |> put_req_header("if-none-match", inm) |> get(path)
      assert c.status == 304, "If-None-Match #{inm}"
      assert c.resp_body == ""
      assert header(c, "etag") == etag
      assert cors?(c)
    end

    assert build_conn()
           |> put_req_header("if-none-match", ~s("stale"))
           |> get(path)
           |> Map.get(:status) == 200

    # If-Modified-Since, honoured only without If-None-Match
    assert build_conn()
           |> put_req_header("if-modified-since", last_modified)
           |> get(path)
           |> Map.get(:status) == 304

    assert build_conn()
           |> put_req_header("if-modified-since", "Mon, 01 Jan 2001 00:00:00 GMT")
           |> get(path)
           |> Map.get(:status) == 200

    assert build_conn()
           |> put_req_header("if-modified-since", "garbage")
           |> get(path)
           |> Map.get(:status) == 200

    assert build_conn()
           |> put_req_header("if-modified-since", last_modified)
           |> put_req_header("if-none-match", ~s("stale"))
           |> get(path)
           |> Map.get(:status) == 200

    conn
  end

  describe "GET /items/:id/pages.jsonl" do
    test "page/2 records, valid against the schema", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/pages.jsonl")
      assert conn.status == 200
      assert header(conn, "content-type") == "application/x-ndjson; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="#{id}.jsonl")
      assert cors?(conn)
      assert header(conn, "access-control-expose-headers") =~ "etag"

      lines = String.split(conn.resp_body, "\n", trim: true)
      assert length(lines) == 2

      for line <- lines do
        record = Jason.decode!(line)
        assert record["schema"] == "ocr_runner.page/2"
        assert JSONSchema.validate(@schema, record) == :ok
      end

      refute conn.resp_body =~ "alice"
    end

    test("conditional GET", %{id: id}, do: assert_conditional(~p"/items/#{id}/pages.jsonl"))

    test "ETag changes when a page changes", %{id: id} do
      etag = build_conn() |> get(~p"/items/#{id}/pages.jsonl") |> header("etag")

      Repo.get_by!(Page, item_id: id, canvas_index: 1)
      |> Ecto.Changeset.change(text: "new text", updated_at: ~N[2030-01-01 00:00:00])
      |> Repo.update!()

      conn =
        build_conn() |> put_req_header("if-none-match", etag) |> get(~p"/items/#{id}/pages.jsonl")

      assert conn.status == 200
      assert header(conn, "etag") != etag
      assert header(conn, "last-modified") == "Tue, 01 Jan 2030 00:00:00 GMT"
    end

    test "404 for unknown items, with CORS" do
      conn = get(build_conn(), ~p"/items/nope/pages.jsonl")
      assert json_response(conn, 404) == %{"error" => "not_found"}
      assert cors?(conn)
    end

    test "the old /api/v1 URL redirects permanently", %{id: id} do
      conn = get(build_conn(), ~p"/api/v1/items/#{id}/pages.jsonl")
      assert redirected_to(conn, 301) == "/items/#{id}/pages.jsonl"
      assert cors?(conn)
    end
  end

  describe "GET /items/:id/text.txt" do
    test "plain text attachment", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/text.txt")
      assert conn.status == 200
      assert header(conn, "content-type") == "text/plain; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="#{id}.txt")
      assert cors?(conn)
      assert conn.resp_body =~ "Ἡ Καθημερινή"
    end

    test("conditional GET", %{id: id}, do: assert_conditional(~p"/items/#{id}/text.txt"))

    test "404" do
      assert get(build_conn(), ~p"/items/nope/text.txt") |> json_response(404)
    end
  end

  describe "GET /items/:id/annotations.json" do
    test "W3C AnnotationCollection", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/annotations.json")
      assert conn.status == 200

      assert header(conn, "content-type") ==
               ~s(application/ld+json; profile="http://www.w3.org/ns/anno.jsonld")

      assert header(conn, "content-disposition") ==
               ~s(attachment; filename="#{id}.annotations.json")

      assert cors?(conn)

      body = Jason.decode!(conn.resp_body)
      assert body["type"] == "AnnotationCollection"
      assert body["id"] == url(~p"/items/#{id}/annotations.json")
      assert body["total"] == 4

      assert hd(body["first"]["items"])["target"] ==
               url(~p"/iiif/items/#{id}/canvas/0") <> "#xywh=100,100,3800,700"
    end

    test("conditional GET", %{id: id}, do: assert_conditional(~p"/items/#{id}/annotations.json"))

    test "404" do
      assert get(build_conn(), ~p"/items/nope/annotations.json") |> json_response(404)
    end
  end

  describe "collections" do
    test "unknown collection is 404" do
      conn = get(build_conn(), ~p"/collections/greek-papers/pages.jsonl")
      assert json_response(conn, 404)
      assert cors?(conn)
    end

    test "streams every finished page of the collection's items", %{id: id} do
      other = insert_item(id: "other-item", manifest_url: "https://example.org/m2", route: %{})
      Repo.insert!(%Page{item_id: other.id, canvas_index: 0, status: "done", text: "other"})

      c =
        Repo.insert!(%OcrRunner.Library.Collection{
          slug: "greek-papers",
          title: "Greek papers",
          filter: "Greek papers",
          source_url: "https://digital-collections.princeton.edu/collections/greek-papers"
        })

      for item_id <- [id, other.id],
          do:
            Repo.insert!(%OcrRunner.Library.CollectionItem{collection_id: c.id, item_id: item_id})

      conn = get(build_conn(), ~p"/collections/greek-papers/pages.jsonl")
      assert conn.status == 200
      assert conn.state == :chunked
      assert header(conn, "content-type") == "application/x-ndjson; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="greek-papers.jsonl")
      assert cors?(conn)

      records = conn.resp_body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      assert Enum.map(records, & &1["record_id"]) == ["#{id}/0", "#{id}/1", "other-item/0"]
      for r <- records, do: assert(JSONSchema.validate(@schema, r) == :ok)
    end

    test "a known collection with no items yet streams nothing" do
      Repo.insert!(%OcrRunner.Library.Collection{
        slug: "empty",
        title: "Empty",
        filter: "Empty",
        source_url: "https://digital-collections.princeton.edu/collections/empty"
      })

      conn = get(build_conn(), ~p"/collections/empty/pages.jsonl")
      assert conn.status == 200 and conn.resp_body == ""
    end

    test "stream_pages/3 with an item-id list (what the collection route calls)", %{id: id} do
      conn = DownloadController.stream_pages(build_conn(), "x y.jsonl", [id, "missing"])
      assert conn.status == 200
      assert header(conn, "content-disposition") == ~s(attachment; filename="x_y.jsonl")
      assert conn.resp_body |> String.split("\n", trim: true) |> length() == 2

      empty = DownloadController.stream_pages(build_conn(), "e.jsonl", [])
      assert empty.status == 200
      assert empty.resp_body == ""
    end

    test "stream_pages/3 stops streaming once the client has gone", %{id: id} do
      conn =
        DownloadController.stream_pages(OcrRunnerWeb.ClosedConnAdapter.conn(self()), "x", [id])

      assert conn.state == :chunked
      # the first chunk fails and nothing more is attempted
      assert_received {:chunk_attempt, _}
      refute_received {:chunk_attempt, _}
    end
  end

  test "CORS preflight", %{id: id} do
    for path <- [
          ~p"/items/#{id}/pages.jsonl",
          ~p"/collections/c/pages.jsonl",
          ~p"/iiif/items/#{id}/manifest.json"
        ] do
      conn = options(build_conn(), path)
      assert conn.status == 204
      assert cors?(conn)
      assert header(conn, "access-control-allow-headers") =~ "if-none-match"
    end
  end

  test "the published schema is served with CORS" do
    conn = get(build_conn(), "/schema/ocr_runner.page.v2.json")
    assert conn.status == 200
    assert cors?(conn)
    assert Jason.decode!(conn.resp_body)["title"] == "ocr_runner.page/2"
  end

  test "data endpoints don't carry the volunteer page's isolation headers", %{id: id} do
    conn = get(build_conn(), ~p"/items/#{id}/pages.jsonl")
    assert get_resp_header(conn, "cross-origin-embedder-policy") == []
    assert get_resp_header(conn, "cross-origin-opener-policy") == []
  end
end
