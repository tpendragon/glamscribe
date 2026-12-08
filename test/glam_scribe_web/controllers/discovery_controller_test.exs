defmodule GlamScribeWeb.DiscoveryControllerTest do
  # sets the page size (app env)
  use GlamScribeWeb.ConnCase, async: false

  import Ecto.Query
  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Institutions, Repo, TestEnv}
  alias GlamScribe.Library.{Item, Page}

  @context "http://iiif.io/api/discovery/1/context.json"

  defp ld(conn, path) do
    conn = get(conn, path)
    assert conn.status == 200
    assert [type] = get_resp_header(conn, "content-type")
    assert type == ~s(application/ld+json; profile="#{@context}")
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    Jason.decode!(conn.resp_body)
  end

  defp items!(n), do: for(_ <- 1..n, do: item!(pages: 1, done: 1))

  test "the collection: totals and first/last pages", %{conn: conn} do
    TestEnv.put_env(:discovery_page_size, 2)
    items!(5)
    item!(pages: 1, done: 0)

    body = ld(conn, ~p"/iiif/discovery/collection.json")
    assert body["@context"] == @context
    assert body["type"] == "OrderedCollection"
    assert body["id"] == url(~p"/iiif/discovery/collection.json")
    assert body["totalItems"] == 5

    assert body["first"] == %{
             "id" => url(~p"/iiif/discovery/page/0.json"),
             "type" => "OrderedCollectionPage"
           }

    assert body["last"]["id"] == url(~p"/iiif/discovery/page/2.json")
    # @context comes first
    assert conn |> get(~p"/iiif/discovery/collection.json") |> Map.get(:resp_body) =~
             ~r/^\{"@context"/
  end

  test "pages: activities oldest first within and across pages, with links", %{conn: conn} do
    TestEnv.put_env(:discovery_page_size, 2)
    [a, b, c, d, e] = items!(5)
    # a changes again: last
    Repo.update_all(from(p in Page, where: p.item_id == ^a.id), set: [text: "changed"])

    first = ld(conn, ~p"/iiif/discovery/page/0.json")
    assert first["type"] == "OrderedCollectionPage"
    assert first["id"] == url(~p"/iiif/discovery/page/0.json")
    assert first["startIndex"] == 0

    assert first["partOf"] == %{
             "id" => url(~p"/iiif/discovery/collection.json"),
             "type" => "OrderedCollection"
           }

    refute Map.has_key?(first, "prev")
    assert first["next"]["id"] == url(~p"/iiif/discovery/page/1.json")

    middle = ld(conn, ~p"/iiif/discovery/page/1.json")
    assert middle["startIndex"] == 2
    assert middle["prev"]["id"] == url(~p"/iiif/discovery/page/0.json")
    assert middle["next"]["id"] == url(~p"/iiif/discovery/page/2.json")

    last = ld(conn, ~p"/iiif/discovery/page/2.json")
    assert last["startIndex"] == 4
    assert last["prev"]["id"] == url(~p"/iiif/discovery/page/1.json")
    refute Map.has_key?(last, "next")

    activities = first["orderedItems"] ++ middle["orderedItems"] ++ last["orderedItems"]

    assert Enum.map(activities, & &1["object"]["id"]) ==
             Enum.map([b, c, d, e, a], &url(~p"/iiif/items/#{&1.id}/manifest.json"))

    assert Enum.map(activities, & &1["type"]) == ~w(Create Create Create Create Update)

    times = Enum.map(activities, &(&1["endTime"] |> DateTime.from_iso8601() |> elem(1)))
    assert times == Enum.sort(times, DateTime)
    assert Enum.all?(activities, &String.ends_with?(&1["endTime"], "Z"))

    [activity | _] = activities
    object = activity["object"]
    assert object["type"] == "Manifest"
    assert object["canonical"] == b.manifest_url

    assert [source, jsonl] = object["seeAlso"]
    assert source["id"] == b.manifest_url and source["type"] == "Dataset"
    assert jsonl["id"] == url(~p"/items/#{b.id}/pages.jsonl")
    assert jsonl["format"] == "application/x-ndjson"
    assert length(first["orderedItems"]) == 2
  end

  test "an empty library has one empty page", %{conn: conn} do
    body = ld(conn, ~p"/iiif/discovery/collection.json")
    assert body["totalItems"] == 0
    assert body["first"] == body["last"]

    page = ld(conn, ~p"/iiif/discovery/page/0.json")
    assert page["orderedItems"] == []
    refute Map.has_key?(page, "next") or Map.has_key?(page, "prev")
  end

  test "a page past the last, or not a page, is a 404", %{conn: conn} do
    TestEnv.put_env(:discovery_page_size, 2)
    items!(2)

    assert ld(conn, ~p"/iiif/discovery/page/0.json")["orderedItems"] |> length() == 2

    for bad <- ~w(1.json -1.json x.json 0 0.jsonl 0.json.json) do
      assert conn |> get("/iiif/discovery/page/#{bad}") |> json_response(404) == %{
               "error" => "not_found"
             }
    end
  end

  test "per institution: only an approved institution's items", %{conn: conn} do
    TestEnv.put_env(:discovery_page_size, 2)
    ours = Institutions.ensure_approved("example.org", "admin@example.org")
    pending = Institutions.ensure_requested("example.net")
    [x, y, z, other] = items!(4)

    Repo.update_all(from(i in Item, where: i.id in ^[x.id, y.id, z.id]),
      set: [institution_id: ours.id]
    )

    Repo.update_all(from(i in Item, where: i.id == ^other.id), set: [institution_id: pending.id])

    base = "/iiif/discovery/institutions/example.org"
    body = ld(conn, base <> "/collection.json")
    assert body["id"] == url(~p"/iiif/discovery/institutions/example.org/collection.json")
    assert body["totalItems"] == 3
    assert body["last"]["id"] == url(~p"/iiif/discovery/institutions/example.org/page/1.json")

    first = ld(conn, base <> "/page/0.json")
    assert first["partOf"]["id"] == body["id"]
    assert first["next"]["id"] == body["last"]["id"]
    second = ld(conn, base <> "/page/1.json")
    assert second["prev"]["id"] == body["first"]["id"]

    ids = Enum.map(first["orderedItems"] ++ second["orderedItems"], & &1["object"]["canonical"])
    assert ids == Enum.map([x, y, z], & &1.manifest_url)

    # the whole library lists everyone's
    assert ld(conn, ~p"/iiif/discovery/collection.json")["totalItems"] == 4

    for path <- [
          "/iiif/discovery/institutions/example.net/collection.json",
          "/iiif/discovery/institutions/example.net/page/0.json",
          "/iiif/discovery/institutions/example.com/collection.json",
          base <> "/page/2.json"
        ] do
      assert conn |> get(path) |> json_response(404) == %{"error" => "not_found"}
    end
  end

  test "CORS preflight", %{conn: conn} do
    conn = options(conn, "/iiif/discovery/collection.json")
    assert conn.status == 204
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
  end
end
