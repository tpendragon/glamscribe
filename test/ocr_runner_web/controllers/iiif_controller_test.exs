defmodule OcrRunnerWeb.IIIFControllerTest do
  use OcrRunnerWeb.ConnCase, async: false
  use OcrRunner.HTTPStub

  import OcrRunner.DatasetFixtures

  alias OcrRunner.HTTPStub
  alias OcrRunner.IIIF.ManifestCache

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")

  setup do
    ManifestCache.clear()
    item = insert_item()
    insert_pages(item)
    {:ok, fetches} = Agent.start_link(fn -> 0 end)

    HTTPStub.stub(fn conn ->
      if conn.request_path =~ v2_id() do
        Agent.update(fetches, &(&1 + 1))
        Req.Test.json(conn, fixture_json("figgy_v2_manifest.json"))
      else
        Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    %{item: item, id: item.id, fetches: fetches}
  end

  defp header(conn, h), do: conn |> get_resp_header(h) |> List.first()

  test "forked manifest: v3, our ids, OCR annotations; source cached", %{id: id, fetches: fetches} do
    conn = get(build_conn(), ~p"/iiif/items/#{id}/manifest.json")
    assert conn.status == 200
    assert header(conn, "content-type") == @iiif
    assert header(conn, "content-disposition") == ~s(inline; filename="#{id}.manifest.json")
    assert header(conn, "access-control-allow-origin") == "*"
    assert header(conn, "etag")

    m = Jason.decode!(conn.resp_body)
    assert m["@context"] == "http://iiif.io/api/presentation/3/context.json"
    assert m["id"] == url(~p"/iiif/items/#{id}/manifest.json")
    assert m["label"] == %{"none" => ["Ἡ Καθημερινή, 1925"]}
    assert m["rights"] == "http://rightsstatements.org/vocab/NKC/1.0/"
    assert hd(m["seeAlso"])["id"] == v2_url()

    [c0, c1] = m["items"]
    assert c0["id"] == url(~p"/iiif/items/#{id}/canvas/0")
    [page] = c0["annotations"]
    assert page["id"] == url(~p"/iiif/items/#{id}/canvas/0/annotations.json")
    assert hd(page["items"])["target"] == c0["id"] <> "#xywh=100,100,3800,700"
    assert hd(page["items"])["body"]["language"] == "el"
    assert [%{"target" => t}] = hd(c1["annotations"])["items"]
    assert t == c1["id"]

    # second request: from the cache, and a 304 when unchanged
    again =
      build_conn()
      |> put_req_header("if-none-match", header(conn, "etag"))
      |> get(~p"/iiif/items/#{id}/manifest.json")

    assert again.status == 304
    assert Agent.get(fetches, & &1) == 1
  end

  test "source unavailable: manifest rebuilt from stored pages", %{id: id} do
    HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
    conn = get(build_conn(), ~p"/iiif/items/#{id}/manifest.json")
    assert conn.status == 200
    m = Jason.decode!(conn.resp_body)
    assert length(m["items"]) == 2
    assert m["label"] == %{"none" => ["Ἡ Καθημερινή, 1925"]}
  end

  test "canvas annotation page", %{id: id} do
    conn = get(build_conn(), ~p"/iiif/items/#{id}/canvas/0/annotations.json")
    assert conn.status == 200
    assert header(conn, "content-type") == @iiif
    assert header(conn, "access-control-allow-origin") == "*"

    page = Jason.decode!(conn.resp_body)
    assert page["@context"] == "http://iiif.io/api/presentation/3/context.json"
    assert page["type"] == "AnnotationPage"
    assert page["id"] == url(~p"/iiif/items/#{id}/canvas/0/annotations.json")

    assert Enum.map(page["items"], & &1["motivation"]) ==
             ~w(supplementing supplementing supplementing)

    assert build_conn()
           |> put_req_header("if-none-match", header(conn, "etag"))
           |> get(~p"/iiif/items/#{id}/canvas/0/annotations.json")
           |> Map.get(:status) == 304
  end

  test "an unfinished canvas has an empty page", %{id: id} do
    OcrRunner.Repo.get_by!(OcrRunner.Library.Page, item_id: id, canvas_index: 1)
    |> Ecto.Changeset.change(status: "offered")
    |> OcrRunner.Repo.update!()

    page =
      build_conn() |> get(~p"/iiif/items/#{id}/canvas/1/annotations.json") |> json_response(200)

    assert page["items"] == []
  end

  test "404s", %{id: id} do
    assert get(build_conn(), ~p"/iiif/items/nope/manifest.json") |> json_response(404)
    assert get(build_conn(), ~p"/iiif/items/nope/canvas/0/annotations.json") |> json_response(404)

    assert get(build_conn(), ~p"/iiif/items/#{id}/canvas/9/annotations.json")
           |> json_response(404)

    assert get(build_conn(), ~p"/iiif/items/#{id}/canvas/x/annotations.json")
           |> json_response(404)

    assert get(build_conn(), ~p"/iiif/items/#{id}/canvas/-1/annotations.json")
           |> json_response(404)
  end
end
