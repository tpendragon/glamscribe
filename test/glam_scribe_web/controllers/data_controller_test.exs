defmodule GlamScribeWeb.DataControllerTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GlamScribe.DatasetFixtures

  test "GET /data documents formats, coordinates, licensing and downloads", %{conn: conn} do
    html = conn |> get(~p"/data") |> html_response(200)
    doc = LazyHTML.from_document(html)

    for id <-
          ~w(data-docs data-struck downloads record record-fields region-fields provenance-fields coordinates iiif lookup-api lookup-api-example source-annotations source-annotations-example source-annotations-requests search-api search-api-matching search-api-source search-api-example change-discovery change-discovery-activities change-discovery-example request-api request-api-example license) do
      assert LazyHTML.query(doc, "##{id}") |> Enum.count() == 1, "missing ##{id}"
    end

    # every documented record key appears in the field tables
    keys = doc |> LazyHTML.query("#record-fields td:first-child") |> LazyHTML.text()

    for k <- ~w(schema record_id text_sha256 languages scripts regions provenance updated_at),
        do: assert(keys =~ k)

    assert LazyHTML.query(doc, ~s(a[href="/schema/glam_scribe.page.v2.json"])) |> Enum.count() ==
             1

    # bulk downloads may redirect to storage: the example follows redirects
    downloads = doc |> LazyHTML.query("#download-example") |> LazyHTML.text()
    assert downloads =~ "curl -L -C - -O " <> url(~p"/collections/SLUG/pages.jsonl.gz")
    assert doc |> LazyHTML.query("#downloads") |> LazyHTML.text() =~ "follow redirects"

    # the manifest request API, with a working example
    example = doc |> LazyHTML.query("#request-api-example") |> LazyHTML.text()
    assert example =~ "/api/v1/manifest_requests"
    assert LazyHTML.query(doc, ~s(#request-api a[href="/request"])) |> Enum.count() == 1
    refute LazyHTML.text(LazyHTML.query(doc, "#iiif")) =~ "seeAlso"

    # the Change Discovery harvester loop: from the last page back by prev
    harvest = doc |> LazyHTML.query("#change-discovery-example") |> LazyHTML.text()
    assert harvest =~ url(~p"/iiif/discovery/institutions/example.org/collection.json")
    assert harvest =~ ".last.id" and harvest =~ ".prev.id" and harvest =~ "&&"
  end

  test "the item page links downloads, the IIIF manifest and Clover", %{conn: conn} do
    item = insert_item()
    insert_pages(item)

    {:ok, view, _html} = live(conn, ~p"/items/#{item.id}")
    manifest = url(~p"/iiif/items/#{item.id}/manifest.json")

    assert has_element?(view, ~s(#download-jsonl[href="/items/#{item.id}/pages.jsonl"]))
    assert has_element?(view, ~s(#download-text[href="/items/#{item.id}/text.txt"]))
    assert has_element?(view, ~s(#iiif-manifest[href="#{manifest}"]))
    assert has_element?(view, ~s(#data-docs-link[href="/data"]))

    clover = view |> element("#open-in-clover") |> render() |> LazyHTML.from_fragment()
    [href] = clover |> LazyHTML.query("a") |> LazyHTML.attribute("href")
    assert "https://clover.iiif.library.northwestern.edu/?iiif-content=" <> state = href

    assert state |> Base.url_decode64!(padding: false) |> URI.decode() |> Jason.decode!() ==
             %{"id" => manifest, "type" => "Manifest"}
  end
end
