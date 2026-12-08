defmodule GlamScribeWeb.SourceAnnotationsControllerTest do
  # the response cache is global
  use GlamScribeWeb.ConnCase, async: false

  import Ecto.Query
  import GlamScribe.DatasetFixtures

  alias GlamScribe.{ManifestLookup, QueryCounter, Repo, ResponseCache}

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")

  setup do
    ResponseCache.clear()
    item = insert_item()
    [p0, p1] = insert_pages(item)
    %{item: item, p0: p0, p1: p1}
  end

  defp base(id), do: GlamScribeWeb.DataLinks.iiif_base(id)
  defp canvas(conn, id), do: get(conn, ~p"/iiif/annotations?#{[canvas: id]}")
  defp manifest(conn, url), do: get(conn, ~p"/iiif/transcription?#{[manifest: url]}")

  describe "GET /iiif/annotations?canvas=" do
    test "a read canvas: its annotations on that canvas, part of the transcription", %{
      conn: conn,
      item: item,
      p0: p0
    } do
      conn = canvas(conn, p0.canvas_id)
      page = json_response(conn, 200)

      assert get_resp_header(conn, "content-type") == [@iiif]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
      assert [_] = get_resp_header(conn, "last-modified")

      assert page["@context"] == "http://iiif.io/api/presentation/3/context.json"
      assert page["type"] == "AnnotationPage"
      # its id is the address it was asked for, as the manifest references it
      assert page["id"] =~ "/iiif/annotations?canvas="
      assert URI.decode_query(URI.parse(page["id"]).query) == %{"canvas" => p0.canvas_id}

      assert page["partOf"] == [
               %{
                 "id" => base(item.id) <> "/transcription.json",
                 "type" => "AnnotationCollection",
                 "label" => %{"none" => ["OCR of #{item.label} (GlamScribe)"]}
               }
             ]

      assert length(page["items"]) == 3

      assert Enum.all?(
               page["items"],
               &String.starts_with?(&1["target"], p0.canvas_id <> "#xywh=")
             )

      # no next/prev: a viewer following `next` from here would fetch the book
      refute Map.has_key?(page, "next")
      refute Map.has_key?(page, "prev")
    end

    test "has the same annotations as the transcription's page for the canvas", %{
      conn: conn,
      item: item,
      p1: p1
    } do
      by_canvas = conn |> canvas(p1.canvas_id) |> json_response(200)

      by_item =
        build_conn()
        |> get(~p"/iiif/items/#{item.id}/transcription/canvas/1/annotations.json")
        |> json_response(200)

      assert by_canvas["items"] == by_item["items"]
      assert [%{"target" => target}] = by_canvas["items"]
      assert target == p1.canvas_id
    end

    test "an unknown canvas is an empty page, 200, cacheable by ETag", %{conn: conn} do
      conn = canvas(conn, "https://example.org/iiif/canvas/nope")
      page = json_response(conn, 200)

      assert get_resp_header(conn, "content-type") == [@iiif]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert page["type"] == "AnnotationPage"
      assert page["items"] == []
      refute Map.has_key?(page, "partOf")
      assert get_resp_header(conn, "last-modified") == []
      assert [etag] = get_resp_header(conn, "etag")

      again =
        build_conn()
        |> put_req_header("if-none-match", "\"other\", " <> etag)
        |> canvas("https://example.org/iiif/canvas/nope")

      assert again.status == 304
    end

    test "a canvas not read yet, or a gold item's, is an empty page", %{
      conn: conn,
      item: item,
      p0: p0,
      p1: p1
    } do
      Repo.update!(Ecto.Changeset.change(p0, status: "pending"))
      assert json_response(canvas(conn, p0.canvas_id), 200)["items"] == []

      Repo.update!(Ecto.Changeset.change(item, status: "gold"))
      assert json_response(canvas(build_conn(), p1.canvas_id), 200)["items"] == []
    end

    test "the same canvas in two items: the one read most recently", %{conn: conn, p0: p0} do
      other = insert_item(%{id: "other-item", manifest_url: "https://example.org/other/manifest"})

      Repo.insert!(%{
        p0
        | id: nil,
          item_id: other.id,
          text: "newer",
          regions: [],
          updated_at: NaiveDateTime.add(p0.updated_at, 60)
      })

      page = conn |> canvas(p0.canvas_id) |> json_response(200)
      assert [%{"body" => %{"value" => "newer"}}] = page["items"]
      assert hd(page["partOf"])["id"] =~ "/iiif/items/other-item/"
    end

    test "a missing, empty or overlong canvas is a 400", %{conn: conn} do
      assert json_response(get(conn, ~p"/iiif/annotations"), 400) == %{
               "error" => "invalid_canvas"
             }

      assert json_response(canvas(build_conn(), ""), 400) == %{"error" => "invalid_canvas"}

      long = "https://example.org/" <> String.duplicate("c", 3000)
      assert json_response(canvas(build_conn(), long), 400) == %{"error" => "invalid_canvas"}
    end

    test "costs one query", %{p0: p0} do
      {conn, queries} = QueryCounter.count(fn -> canvas(build_conn(), p0.canvas_id) end)
      assert conn.status == 200
      assert length(queries) == 1

      {conn, queries} = QueryCounter.count(fn -> canvas(build_conn(), "https://x.test/c") end)
      assert conn.status == 200
      assert length(queries) == 1
    end

    test "the query uses the partial canvas_id index", %{item: item, p0: p0} do
      # a book's worth of read pages, so canvas_id is the selective column
      now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)

      Repo.insert_all(
        GlamScribe.Library.Page,
        for n <- 2..400 do
          %{
            item_id: item.id,
            canvas_index: n,
            canvas_id: "#{item.manifest_url}/canvas/n#{n}",
            status: "done",
            inserted_at: now,
            updated_at: now
          }
        end
      )

      Repo.query!("ANALYZE pages")
      Repo.query!("ANALYZE items")

      {sql, params} = Repo.to_sql(:all, ManifestLookup.done_page_query(p0.canvas_id))

      plan =
        Repo.query!("EXPLAIN " <> sql, params).rows |> Enum.map_join("\n", &hd/1)

      assert plan =~ "pages_canvas_id_index"
      assert {_, _} = ManifestLookup.find_done_page(p0.canvas_id)
    end
  end

  describe "GET /iiif/transcription?manifest=" do
    test "a manifest we have: the item's transcription, named in Content-Location", %{
      conn: conn,
      item: item
    } do
      conn = manifest(conn, v2_url() <> ".json")
      body = json_response(conn, 200)

      assert get_resp_header(conn, "content-type") == [@iiif]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert get_resp_header(conn, "content-location") == [base(item.id) <> "/transcription.json"]
      assert [etag] = get_resp_header(conn, "etag")

      by_item = build_conn() |> get(~p"/iiif/items/#{item.id}/transcription.json")
      assert by_item.resp_body == conn.resp_body
      assert body["type"] == "AnnotationCollection"
      assert body["total"] == 4
      assert body["first"]["id"] =~ "/transcription/canvas/0/annotations.json"

      again = build_conn() |> put_req_header("if-none-match", etag) |> manifest(v2_url())
      assert again.status == 304
    end

    test "a cached collection doesn't read the pages again", %{item: item} do
      _ = manifest(build_conn(), v2_url())
      # settle the cache: the item's newest page must be old enough to cache
      ResponseCache.clear()

      old = NaiveDateTime.add(NaiveDateTime.utc_now(), -3600) |> NaiveDateTime.truncate(:second)

      Repo.update_all(from(p in GlamScribe.Library.Page, where: p.item_id == ^item.id),
        set: [updated_at: old]
      )

      Repo.update!(Ecto.Changeset.change(item, updated_at: old))

      {_, first} = QueryCounter.count(fn -> manifest(build_conn(), v2_url()) end)
      {conn, second} = QueryCounter.count(fn -> manifest(build_conn(), v2_url()) end)

      assert conn.status == 200
      # lookup, item, freshness: the pages themselves aren't read again
      assert length(second) < length(first)
      assert length(second) <= 3
    end

    test "a manifest we don't have is an empty collection, 200", %{conn: conn} do
      conn = manifest(conn, "https://example.org/nothing/manifest")
      body = json_response(conn, 200)

      assert body["type"] == "AnnotationCollection"
      assert body["total"] == 0
      refute Map.has_key?(body, "first")

      assert URI.decode_query(URI.parse(body["id"]).query) == %{
               "manifest" => "https://example.org/nothing/manifest"
             }

      assert get_resp_header(conn, "content-location") == []
      assert [_] = get_resp_header(conn, "etag")
    end

    test "a gold item's manifest is an empty collection", %{conn: conn, item: item} do
      Repo.update!(Ecto.Changeset.change(item, status: "gold"))
      assert json_response(manifest(conn, v2_url()), 200)["total"] == 0
    end

    test "a missing or invalid manifest is a 400", %{conn: conn} do
      assert json_response(get(conn, ~p"/iiif/transcription"), 400) == %{
               "error" => "invalid_manifest"
             }

      assert json_response(manifest(build_conn(), "nope"), 400) == %{
               "error" => "invalid_manifest"
             }
    end
  end

  test "CORS preflight is answered for both", %{conn: conn} do
    for path <- ["/iiif/annotations", "/iiif/transcription"] do
      resp = options(conn, path)
      assert resp.status == 204
      assert get_resp_header(resp, "access-control-allow-origin") == ["*"]
    end
  end
end
