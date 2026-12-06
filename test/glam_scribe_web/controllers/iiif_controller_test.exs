defmodule GlamScribeWeb.IIIFControllerTest do
  # the response cache is global
  use GlamScribeWeb.ConnCase, async: false
  use GlamScribe.HTTPStub

  @moduletag :capture_log

  import GlamScribe.DatasetFixtures

  alias GlamScribe.{HTTPStub, Repo, ResponseCache}
  alias GlamScribe.IIIF.{ItemManifest, ManifestStore}
  alias GlamScribe.Library.{Item, Page}

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")

  setup do
    ResponseCache.clear()
    ManifestStore.clear_failures()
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

  defp store_fixture_manifest(id) do
    body = File.read!(fixture_path("figgy_v2_manifest.json"))
    {:ok, _} = ManifestStore.put(id, %{url: v2_url(), body: body, etag: ~s("v1")})
  end

  defp fetches(agent), do: Agent.get(agent, & &1)

  test "a stored source manifest: the fork is built without asking Figgy",
       %{id: id, fetches: fetches} do
    store_fixture_manifest(id)
    HTTPStub.stub(fn conn -> flunk("unexpected request #{conn.request_path}") end)

    m = build_conn() |> get(~p"/iiif/items/#{id}/manifest.json") |> json_response(200)
    assert m["rights"] == "http://rightsstatements.org/vocab/NKC/1.0/"
    # the source manifest is named in the JSON (not linked on the website)
    assert [%{"id" => source, "type" => "Manifest"} | _] = m["seeAlso"]
    assert source == v2_url()
    assert fetches(fetches) == 0
  end

  test "the manifest advertises search, and the service answers", %{id: id} do
    store_fixture_manifest(id)
    m = build_conn() |> get(~p"/iiif/items/#{id}/manifest.json") |> json_response(200)

    assert [%{"type" => "SearchService2", "id" => v2}, %{"type" => "SearchService1", "id" => v1}] =
             m["service"]

    for service <- [v1, v2] do
      # as Mirador and the Universal Viewer ask: `<id>?q=`
      path = URI.parse(service).path
      assert build_conn() |> get(path <> "?q=παραγραφος") |> json_response(200)
    end
  end

  test "the fork credits the item's institution", %{id: id} do
    store_fixture_manifest(id)
    inst = GlamScribe.Institutions.get_by_domain("princeton.edu")
    Repo.update_all(Item, set: [institution_id: inst.id])

    m = build_conn() |> get(~p"/iiif/items/#{id}/manifest.json") |> json_response(200)

    assert %{"value" => %{"none" => ["Princeton University (princeton.edu)"]}} =
             Enum.find(m["metadata"], &(&1["label"] == %{"en" => ["Contributing institution"]}))
  end

  test "built manifests are cached while the item's data is unchanged", %{id: id} do
    store_fixture_manifest(id)
    old = ~N[2020-01-01 00:00:00]
    Repo.update_all(Item, set: [updated_at: old])
    Repo.update_all(Page, set: [updated_at: old])

    first = get(build_conn(), ~p"/iiif/items/#{id}/manifest.json")
    assert ResponseCache.stats().entries == 1

    {again, queries} =
      GlamScribe.QueryCounter.count(fn ->
        get(build_conn(), ~p"/iiif/items/#{id}/manifest.json")
      end)

    assert again.resp_body == first.resp_body
    # freshness (item + page aggregate) and the manifest version, nothing else
    assert length(queries) == 3

    # a page change gives a new version: rebuilt
    Repo.get_by!(Page, item_id: id, canvas_index: 1)
    |> Ecto.Changeset.change(text: "new", updated_at: ~N[2021-01-01 00:00:00])
    |> Repo.update!()

    changed = get(build_conn(), ~p"/iiif/items/#{id}/manifest.json")
    assert changed.resp_body != first.resp_body
    assert changed.resp_body =~ ~s("value":"new")
    assert ResponseCache.stats().entries == 1
  end

  test "data changed this second isn't cached (timestamps are whole seconds)", %{id: id} do
    store_fixture_manifest(id)
    assert get(build_conn(), ~p"/iiif/items/#{id}/manifest.json").status == 200
    assert ResponseCache.stats().entries == 0
  end

  test "an item ingested before manifests were stored: fetched once, then stored",
       %{id: id, fetches: fetches} do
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
    assert fetches(fetches) == 1
    assert %ItemManifest{source_url: source} = ManifestStore.get(id)
    assert source == v2_url()
  end

  test "source unavailable: rebuilt from stored pages, and Figgy isn't asked again soon",
       %{id: id} do
    {:ok, misses} = Agent.start_link(fn -> 0 end)

    HTTPStub.stub(fn conn ->
      Agent.update(misses, &(&1 + 1))
      Plug.Conn.send_resp(conn, 404, "")
    end)

    old = ~N[2020-01-01 00:00:00]
    Repo.update_all(Item, set: [updated_at: old])
    Repo.update_all(Page, set: [updated_at: old])

    for _ <- 1..3 do
      conn = get(build_conn(), ~p"/iiif/items/#{id}/manifest.json")
      assert conn.status == 200
      m = Jason.decode!(conn.resp_body)
      assert length(m["items"]) == 2
      assert m["label"] == %{"none" => ["Ἡ Καθημερινή, 1925"]}
    end

    assert fetches(misses) == 1
    # the fallback isn't cached: once the failure is forgotten, it's retried
    assert ResponseCache.stats().entries == 0
    ManifestStore.clear_failures()
    get(build_conn(), ~p"/iiif/items/#{id}/manifest.json")
    assert fetches(misses) == 2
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

  test "a canvas's text, as plain text", %{id: id} do
    conn = get(build_conn(), ~p"/iiif/items/#{id}/canvas/0/text.txt")
    assert conn.status == 200
    assert header(conn, "content-type") == "text/plain; charset=utf-8"
    assert header(conn, "access-control-allow-origin") == "*"

    {:ok, record} =
      GlamScribe.Dataset.canvas_record(GlamScribe.Repo.get!(GlamScribe.Library.Item, id), 0)

    assert conn.resp_body == record["text"]

    manifest = build_conn() |> get(~p"/iiif/items/#{id}/manifest.json") |> json_response(200)
    assert [%{"id" => text_url}] = hd(manifest["items"])["rendering"]
    assert text_url == url(~p"/iiif/items/#{id}/canvas/0/text.txt")

    # unfinished: nothing yet; no such canvas: 404
    GlamScribe.Repo.get_by!(GlamScribe.Library.Page, item_id: id, canvas_index: 1)
    |> Ecto.Changeset.change(status: "offered")
    |> GlamScribe.Repo.update!()

    assert build_conn() |> get(~p"/iiif/items/#{id}/canvas/1/text.txt") |> response(200) == ""
    assert build_conn() |> get(~p"/iiif/items/#{id}/canvas/9/text.txt") |> Map.get(:status) == 404
  end

  test "an unfinished canvas has an empty page", %{id: id} do
    GlamScribe.Repo.get_by!(GlamScribe.Library.Page, item_id: id, canvas_index: 1)
    |> Ecto.Changeset.change(status: "offered")
    |> GlamScribe.Repo.update!()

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
