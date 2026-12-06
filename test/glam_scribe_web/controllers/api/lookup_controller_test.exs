defmodule GlamScribeWeb.Api.LookupControllerTest do
  use GlamScribeWeb.ConnCase, async: true
  use GlamScribe.HTTPStub

  import Ecto.Query
  import GlamScribe.DatasetFixtures

  alias GlamScribe.{HTTPStub, ManifestRequests, Repo}
  alias GlamScribe.Library.{Item, Page}

  @yale "https://collections.library.yale.edu/manifests/2002826"

  # its own client address per test: the per-IP limit is global
  setup %{conn: conn} do
    n = System.unique_integer([:positive])
    ip = {203, 0, rem(div(n, 250), 250), rem(n, 250) + 1}
    HTTPStub.stub(fn c -> Plug.Conn.send_resp(c, 404, "") end)
    %{conn: Map.put(conn, :remote_ip, ip)}
  end

  defp lookup(conn, manifest), do: get(conn, ~p"/api/v1/lookup?#{[manifest: manifest]}")

  describe "an item we have" do
    setup do
      item = insert_item()
      insert_pages(item)
      %{item: item}
    end

    test "answers with the item, its IIIF links and each canvas", %{conn: conn, item: item} do
      conn = lookup(conn, v2_url())
      body = json_response(conn, 200)

      assert body["manifest"] == v2_url()
      assert body["item"]["id"] == item.id
      assert body["item"]["label"] == item.label
      assert body["item"]["url"] =~ "/items/#{item.id}"

      pages = Repo.all(from p in Page, where: p.item_id == ^item.id, order_by: p.canvas_index)
      done = Enum.count(pages, &(&1.status == "done"))
      assert body["item"]["pages"] == %{"total" => length(pages), "done" => done}

      assert body["iiif"]["search"]["v1"] =~ "/iiif/items/#{item.id}/search/1"
      assert body["iiif"]["search"]["v2"] =~ "/iiif/items/#{item.id}/search/2"
      assert body["iiif"]["source_search"]["v2"] =~ "/iiif/search/2/https%3A%2F%2F"
      assert body["iiif"]["transcription"] =~ "/iiif/items/#{item.id}/transcription.json"
      assert body["iiif"]["manifest"] =~ "/iiif/items/#{item.id}/manifest.json"
      assert body["iiif"]["annotations"] =~ "/items/#{item.id}/annotations.json"
      assert body["text"] =~ "/items/#{item.id}/text.txt"

      assert length(body["canvases"]) == length(pages)

      for {c, p} <- Enum.zip(body["canvases"], pages) do
        assert c["index"] == p.canvas_index
        assert c["id"] == p.canvas_id
        assert c["done"] == (p.status == "done")
        assert c["target"] =~ "/iiif/items/#{item.id}/canvas/#{p.canvas_index}"

        assert c["transcription"] =~
                 "/iiif/items/#{item.id}/transcription/canvas/#{p.canvas_index}/annotations.json"

        assert c["annotations"] == c["target"] <> "/annotations.json"
        assert c["text"] == c["target"] <> "/text.txt"
      end

      # readable from any page, and cacheable
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert [etag] = get_resp_header(conn, "etag")
      assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]

      again =
        build_conn() |> put_req_header("if-none-match", etag) |> lookup(v2_url())

      assert again.status == 304
    end

    test "the canvas links resolve: transcription on the source canvas, annotations on ours", %{
      conn: conn
    } do
      [first | _] = lookup(conn, v2_url()) |> json_response(200) |> Map.fetch!("canvases")

      page = build_conn() |> get(URI.parse(first["annotations"]).path) |> json_response(200)
      assert [anno | _] = page["items"]
      assert String.starts_with?(anno["target"], first["target"])

      page = build_conn() |> get(URI.parse(first["transcription"]).path) |> json_response(200)
      assert [anno | _] = page["items"]
      assert String.starts_with?(anno["target"], first["id"] <> "#xywh=")
    end

    test "other spellings of the same manifest match", %{conn: conn, item: item} do
      http = String.replace(v2_url(), "https://", "http://")

      for spelling <- [
            v2_url() <> ".json",
            v2_url() <> "/",
            http,
            "  " <> v2_url() <> "#canvas-3  "
          ] do
        assert json_response(lookup(conn, spelling), 200)["item"]["id"] == item.id,
               "expected #{inspect(spelling)} to match"
      end
    end

    test "our own forked manifest URL finds its item", %{conn: conn, item: item} do
      own = GlamScribeWeb.DataLinks.manifest(item.id)
      assert json_response(lookup(conn, own), 200)["item"]["id"] == item.id
    end

    test "a gold (eval) item is not found", %{conn: conn, item: item} do
      item |> Ecto.Changeset.change(status: "gold") |> Repo.update!()
      assert json_response(lookup(conn, v2_url()), 404)["error"] == "not_found"
    end
  end

  test "an item with no pages read yet still answers, with nothing done", %{conn: conn} do
    insert_item(%{id: "abc123", manifest_url: "https://example.org/iiif/abc/manifest.json"})

    body =
      conn |> lookup("https://example.org/iiif/abc/manifest.json") |> json_response(200)

    assert body["item"]["pages"] == %{"total" => 0, "done" => 0}
    assert body["canvases"] == []
  end

  test "an unknown manifest is a 404 saying how to request it", %{conn: conn} do
    conn = lookup(conn, "https://example.org/nothing/manifest")
    body = json_response(conn, 404)

    assert body["error"] == "not_found"
    assert body["request"]["url"] =~ "/api/v1/manifest_requests"
    assert body["request"]["body"] == %{"url" => "https://example.org/nothing/manifest"}
    assert body["requested"] == nil
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
  end

  test "a 404 mentions a request already waiting for that manifest", %{conn: conn} do
    {:ok, req} = ManifestRequests.create(%{"url" => @yale}, ip: "192.0.2.77")
    assert req.status == "pending"

    body = conn |> lookup(@yale <> "/") |> json_response(404)

    assert body["requested"]["status"] == "pending"
    assert body["requested"]["status_url"] =~ "/api/v1/manifest_requests/#{req.public_id}"
  end

  test "a missing or non-http manifest is a 400", %{conn: conn} do
    assert json_response(get(conn, ~p"/api/v1/lookup"), 400) == %{"error" => "invalid_manifest"}

    for bad <- ["", "not a url", "ftp://example.org/manifest", "javascript:alert(1)"] do
      assert json_response(lookup(conn, bad), 400) == %{"error" => "invalid_manifest"}
    end

    long = "https://example.org/" <> String.duplicate("a", 3000)
    assert json_response(lookup(conn, long), 400) == %{"error" => "invalid_manifest"}
  end

  test "a CORS preflight is answered", %{conn: conn} do
    conn = options(conn, ~p"/api/v1/lookup")

    assert conn.status == 204
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    assert get_resp_header(conn, "access-control-allow-methods") == ["GET, HEAD, OPTIONS"]
  end

  test "the lookup doesn't match a different item on the same host", %{conn: conn} do
    insert_item(%{id: "other1", manifest_url: "https://example.org/a/manifest"})
    assert conn |> lookup("https://example.org/b/manifest") |> json_response(404)
    refute Repo.get_by(Item, manifest_url: "https://example.org/b/manifest")
  end
end
