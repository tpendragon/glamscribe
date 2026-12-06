defmodule GlamScribeWeb.IIIFSearchControllerTest do
  # the response cache and rate limiter are global
  use GlamScribeWeb.ConnCase, async: false

  import Ecto.Query
  import GlamScribe.DatasetFixtures

  alias GlamScribe.{QueryCounter, RateLimiter, Repo, ResponseCache}
  alias GlamScribe.Library.Page

  @v1 ~s(application/ld+json; profile="http://iiif.io/api/search/1/context.json")
  @v2 ~s(application/ld+json; profile="http://iiif.io/api/search/2/context.json")

  setup %{conn: conn} do
    ResponseCache.clear()
    item = insert_item()
    [p0, p1] = insert_pages(item)
    n = System.unique_integer([:positive])
    ip = {192, 0, rem(div(n, 250), 250), rem(n, 250) + 1}
    %{conn: Map.put(conn, :remote_ip, ip), item: item, p0: p0, p1: p1}
  end

  defp base(id), do: GlamScribeWeb.DataLinks.iiif_base(id)
  defp encoded(url), do: URI.encode(url, &URI.char_unreserved?/1)

  describe "version 1 (Mirador, Universal Viewer)" do
    test "resources on our canvases, hits with the words around them", %{conn: conn, item: item} do
      conn = get(conn, "/iiif/items/#{item.id}/search/1?q=παραγραφος")
      body = json_response(conn, 200)

      assert get_resp_header(conn, "content-type") == [@v1]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert body["@type"] == "sc:AnnotationList"
      assert body["@id"] =~ "/iiif/items/#{item.id}/search/1?q="
      assert body["within"]["total"] == 1
      assert body["startIndex"] == 0

      assert [res] = body["resources"]
      assert res["resource"] == %{"@type" => "cnt:ContentAsText", "chars" => "παράγραφος"}
      # the same box as the region's annotation
      assert res["on"] =~ ~r"^#{base(item.id)}/canvas/0#xywh=\d+,\d+,\d+,\d+$"
      assert res["@id"] =~ "#{base(item.id)}/canvas/0/annotation/r"

      assert [hit] = body["hits"]
      assert hit["annotations"] == [res["@id"]]
      assert hit["match"] == "παράγραφος"
      assert hit["before"] == "Δεύτερη "
      assert hit["after"] == "."
      refute Map.has_key?(body, "next")
    end

    test "the hit lands on its annotation's box", %{conn: conn, item: item} do
      [res] =
        conn
        |> get("/iiif/items/#{item.id}/search/1?q=παραγραφος")
        |> json_response(200)
        |> Map.fetch!("resources")

      anno =
        build_conn()
        |> get(~p"/iiif/items/#{item.id}/canvas/0/annotations.json")
        |> json_response(200)
        |> Map.fetch!("items")
        |> Enum.find(&(&1["body"]["value"] =~ "παράγραφος"))

      assert res["on"] == anno["target"]
      assert String.starts_with?(res["@id"], anno["id"] <> "/match/")
    end

    test "a page read whole lands on its whole canvas", %{conn: conn, item: item, p1: p1} do
      [res] =
        conn
        |> get("/iiif/items/#{item.id}/search/1?q=δυο")
        |> json_response(200)
        |> Map.fetch!("resources")

      assert res["on"] == "#{base(item.id)}/canvas/1#xywh=0,0,#{p1.width},#{p1.height}"
    end

    test "a page with no size lands on its canvas; a bad page number is the first", %{
      conn: conn,
      item: item,
      p1: p1
    } do
      p1
      |> Ecto.Changeset.change(
        width: nil,
        height: nil,
        updated_at: NaiveDateTime.add(p1.updated_at, 5)
      )
      |> Repo.update!()

      body = conn |> get("/iiif/items/#{item.id}/search/1?q=δυο&page=abc") |> json_response(200)
      assert body["startIndex"] == 0
      assert [%{"on" => on}] = body["resources"]
      assert on == "#{base(item.id)}/canvas/1"
    end

    test "paging", %{conn: conn, item: item, p1: p1} do
      p1
      |> Ecto.Changeset.change(
        text: String.duplicate("λέξη ", 450),
        updated_at: NaiveDateTime.add(p1.updated_at, 5)
      )
      |> Repo.update!()

      body = conn |> get("/iiif/items/#{item.id}/search/1?q=λεξη") |> json_response(200)
      assert body["within"]["total"] == 450
      assert length(body["resources"]) == 200
      assert body["within"]["first"] =~ "q="
      assert body["within"]["last"] =~ "page=2"
      assert body["next"] =~ "page=1"

      last =
        build_conn()
        |> get(URI.parse(body["within"]["last"]) |> then(&"#{&1.path}?#{&1.query}"))
        |> json_response(200)

      assert last["startIndex"] == 400
      assert length(last["resources"]) == 50
      assert last["prev"] =~ "page=1"
      refute Map.has_key?(last, "next")
    end

    test "no q, or nothing found, is an empty list", %{conn: conn, item: item} do
      for q <- ["", "nothinglikethis"] do
        body = conn |> get("/iiif/items/#{item.id}/search/1?q=#{q}") |> json_response(200)
        assert body["within"]["total"] == 0
        assert body["resources"] == []
        assert body["hits"] == []
      end

      assert build_conn() |> get("/iiif/items/#{item.id}/search/1") |> json_response(200)
    end

    test "unsupported parameters are listed as ignored", %{conn: conn, item: item} do
      body =
        conn
        |> get("/iiif/items/#{item.id}/search/1?q=x1&motivation=painting&user=me")
        |> json_response(200)

      assert body["within"]["ignored"] == ["motivation", "user"]
    end
  end

  describe "version 2 (Clover)" do
    test "supplementing items, contextualizing hits with a TextQuoteSelector", %{
      conn: conn,
      item: item
    } do
      conn = get(conn, "/iiif/items/#{item.id}/search/2?q=παραγραφος")
      body = json_response(conn, 200)

      assert get_resp_header(conn, "content-type") == [@v2]
      assert body["@context"] == "http://iiif.io/api/search/2/context.json"
      assert body["type"] == "AnnotationPage"
      assert body["partOf"]["type"] == "AnnotationCollection"
      assert body["partOf"]["total"] == 1

      assert [item_anno] = body["items"]
      assert item_anno["motivation"] == "supplementing"
      assert item_anno["body"]["value"] == "παράγραφος"
      assert item_anno["target"] =~ "#{base(item.id)}/canvas/0#xywh="

      assert [%{"items" => [hit]}] = body["annotations"]
      assert hit["motivation"] == "contextualizing"
      assert hit["target"]["source"] == %{"id" => item_anno["id"], "type" => "Annotation"}

      assert [
               %{
                 "type" => "TextQuoteSelector",
                 "prefix" => "Δεύτερη ",
                 "exact" => "παράγραφος",
                 "suffix" => "."
               }
             ] =
               hit["target"]["selector"]
    end

    test "nothing found: no annotations; ignored parameters listed", %{conn: conn, item: item} do
      body =
        conn
        |> get("/iiif/items/#{item.id}/search/2?q=nothinglikethis&date=2020")
        |> json_response(200)

      assert body["items"] == []
      refute Map.has_key?(body, "annotations")
      refute Map.has_key?(body["partOf"], "first")
      assert body["ignored"] == ["date"]
    end

    test "paging links", %{conn: conn, item: item, p1: p1} do
      p1
      |> Ecto.Changeset.change(
        text: String.duplicate("λέξη ", 250),
        updated_at: NaiveDateTime.add(p1.updated_at, 5)
      )
      |> Repo.update!()

      body = conn |> get("/iiif/items/#{item.id}/search/2?q=λεξη") |> json_response(200)
      assert body["next"] == %{"id" => body["partOf"]["last"]["id"], "type" => "AnnotationPage"}

      second =
        build_conn() |> get("/iiif/items/#{item.id}/search/2?q=λεξη&page=1") |> json_response(200)

      assert length(second["items"]) == 50
      assert second["prev"]["id"] =~ "/search/2?q="
    end
  end

  describe "by source manifest" do
    test "hits on the source manifest's canvases", %{conn: conn, item: item, p0: p0} do
      body = conn |> get("/iiif/search/1/#{encoded(v2_url())}?q=παραγραφος") |> json_response(200)

      assert [res] = body["resources"]
      assert res["on"] =~ ~r"^#{Regex.escape(p0.canvas_id)}#xywh="
      assert res["@id"] =~ "#{base(item.id)}/transcription/canvas/0/annotation/"
      assert body["@id"] =~ "/iiif/search/1/#{encoded(v2_url())}?q="

      body2 =
        build_conn()
        |> get("/iiif/search/2/#{encoded(v2_url() <> ".json")}?q=παραγραφος")
        |> json_response(200)

      assert [%{"target" => target}] = body2["items"]
      assert String.starts_with?(target, p0.canvas_id <> "#xywh=")
    end

    test "a manifest we don't have answers no hits, 200", %{conn: conn} do
      conn =
        get(conn, "/iiif/search/2/#{encoded("https://library.example.edu/none/manifest")}?q=word")

      body = json_response(conn, 200)
      assert get_resp_header(conn, "content-type") == [@v2]
      assert body["items"] == []
      assert body["partOf"]["total"] == 0
      assert [_] = get_resp_header(conn, "etag")

      body1 =
        build_conn()
        |> get("/iiif/search/1/#{encoded("https://x.example.edu/m")}?q=w")
        |> json_response(200)

      assert body1["within"]["total"] == 0
    end

    test "something that isn't a URL is a 400", %{conn: conn} do
      assert conn |> get("/iiif/search/1/not-a-url?q=x") |> json_response(400) == %{
               "error" => "invalid_manifest"
             }
    end
  end

  test "unknown and gold items are 404s", %{conn: conn, item: item} do
    assert conn |> get("/iiif/items/nope/search/1?q=x") |> json_response(404)
    Repo.update!(Ecto.Changeset.change(item, status: "gold"))
    assert build_conn() |> get("/iiif/items/#{item.id}/search/2?q=x") |> json_response(404)
  end

  test "an unchanged answer is a 304 after one query", %{conn: conn, item: item} do
    conn = get(conn, "/iiif/items/#{item.id}/search/1?q=παραγραφος")
    [etag] = get_resp_header(conn, "etag")

    {again, queries} =
      QueryCounter.count(fn ->
        build_conn()
        |> put_req_header("if-none-match", etag)
        |> get("/iiif/items/#{item.id}/search/1?q=παραγραφος")
      end)

    assert again.status == 304
    assert length(queries) == 2

    # another query, another answer
    other =
      build_conn()
      |> put_req_header("if-none-match", etag)
      |> get("/iiif/items/#{item.id}/search/1?q=δευτερη")

    assert other.status == 200
  end

  test "a re-read page changes the answer", %{conn: conn, item: item, p1: p1} do
    assert conn
           |> get("/iiif/items/#{item.id}/search/1?q=καινουργιο")
           |> json_response(200)
           |> get_in(["within", "total"]) == 0

    p1
    |> Ecto.Changeset.change(text: "καινούργιο", updated_at: NaiveDateTime.add(p1.updated_at, 5))
    |> Repo.update!()

    assert build_conn()
           |> get("/iiif/items/#{item.id}/search/1?q=καινουργιο")
           |> json_response(200)
           |> get_in(["within", "total"]) == 1
  end

  test "searches are limited per address", %{conn: conn, item: item} do
    config = Application.get_env(:glam_scribe, GlamScribeWeb.Plugs.RateLimit, [])

    Application.put_env(
      :glam_scribe,
      GlamScribeWeb.Plugs.RateLimit,
      Keyword.put(config, :search_per_ip_per_minute, 1)
    )

    on_exit(fn ->
      Application.put_env(:glam_scribe, GlamScribeWeb.Plugs.RateLimit, config)
      RateLimiter.reset()
    end)

    assert get(conn, "/iiif/items/#{item.id}/search/1?q=a1").status == 200

    limited =
      build_conn()
      |> Map.put(:remote_ip, conn.remote_ip)
      |> get("/iiif/items/#{item.id}/search/1?q=a2")

    assert limited.status == 429
    # readable cross-origin, so a viewer can say why
    assert get_resp_header(limited, "access-control-allow-origin") == ["*"]
  end

  test "every search slot taken: a 503 to retry, not cached", %{conn: conn, item: item} do
    Application.put_env(:glam_scribe, :search_slots, 0)
    on_exit(fn -> Application.delete_env(:glam_scribe, :search_slots) end)

    busy = get(conn, "/iiif/items/#{item.id}/search/2?q=παραγραφος")
    assert json_response(busy, 503)["error"] == "busy"
    assert get_resp_header(busy, "retry-after") == ["5"]
    assert get_resp_header(busy, "etag") == []
    assert get_resp_header(busy, "cache-control") == ["no-store"]

    # an empty query searches nothing, so needs no slot
    assert build_conn() |> get("/iiif/items/#{item.id}/search/2?q=") |> json_response(200)
  end

  test "only the ETag validates: If-Modified-Since alone is searched again", %{
    conn: conn,
    item: item
  } do
    conn = get(conn, "/iiif/items/#{item.id}/search/1?q=παραγραφος")
    assert get_resp_header(conn, "last-modified") == []
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]

    again =
      build_conn()
      |> put_req_header("if-modified-since", "Fri, 01 Jan 2100 00:00:00 GMT")
      |> get("/iiif/items/#{item.id}/search/1?q=παραγραφος")

    assert again.status == 200
  end

  test "CORS preflight", %{conn: conn, item: item} do
    resp = options(conn, "/iiif/items/#{item.id}/search/1")
    assert resp.status == 204
  end

  test "the page doesn't change in the database", %{conn: conn, item: item} do
    before = Repo.all(from p in Page, where: p.item_id == ^item.id, select: {p.id, p.updated_at})
    _ = get(conn, "/iiif/items/#{item.id}/search/1?q=παραγραφος")

    assert Repo.all(from p in Page, where: p.item_id == ^item.id, select: {p.id, p.updated_at}) ==
             before
  end
end
