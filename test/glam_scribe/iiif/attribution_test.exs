defmodule GlamScribe.IIIF.AttributionTest do
  use GlamScribe.DataCase, async: true

  alias GlamScribe.IIIF.{Attribution, ManifestStore}
  alias GlamScribe.Library.Item
  alias GlamScribe.Repo

  doctest GlamScribe.IIIF.Attribution

  # the shapes of the sources' manifests (December 2026), cut down
  @sources %{
    "Brown (v2 related)" =>
      {%{
         "related" => %{
           "@id" => "https://repository.library.brown.edu/studio/item/bdr:303432/",
           "format" => "text/html"
         }
       }, "https://repository.library.brown.edu/studio/item/bdr:303432/", nil},
    "Figgy (v2 rendering in HTML)" =>
      {%{
         "rendering" => %{
           "@id" => "http://arks.princeton.edu/ark:/88435/dc0p096k34q",
           "format" => "text/html"
         },
         "metadata" => [
           %{"label" => "Rendered Holding Location", "value" => ["Mudd Manuscript Library"]}
         ]
       }, "http://arks.princeton.edu/ark:/88435/dc0p096k34q", "Mudd Manuscript Library"},
    "SLU's CONTENTdm (Source link; Contributing Institution over Repository)" =>
      {%{
         "metadata" => [
           %{"label" => "Repository", "value" => "CONTENTdm - Saint Louis University Libraries"},
           %{
             "label" => "Contributing Institution",
             "value" => "Saint Louis University Libraries Special Collections"
           },
           %{
             "label" => "Source",
             "value" =>
               ~s(<span>From: <a href="https://digitalcollections.slu.edu/digital/collection/historicpub/id/24608">Y</a></span>)
           }
         ]
       }, "https://digitalcollections.slu.edu/digital/collection/historicpub/id/24608",
       "Saint Louis University Libraries Special Collections"},
    "Stanford (Available Online, single-quoted href)" =>
      {%{
         "metadata" => [
           %{
             "label" => "Available Online",
             "value" =>
               "<a href='https://purl.stanford.edu/mt515nn2753'>https://purl.stanford.edu/mt515nn2753</a>"
           }
         ]
       }, "https://purl.stanford.edu/mt515nn2753", nil},
    "Penn (v3, a bare URL in Available Online; Physical Location)" =>
      {%{
         "rendering" => [%{"id" => "https://x.upenn.edu/pdf", "format" => "application/pdf"}],
         "metadata" => [
           %{
             "label" => %{"none" => ["Available Online"]},
             "value" => %{"none" => ["https://digitalcollections.library.upenn.edu/items/587f"]}
           },
           %{
             "label" => %{"none" => ["Physical Location"]},
             "value" => %{"none" => ["Kislak Center"]}
           }
         ]
       }, "https://digitalcollections.library.upenn.edu/items/587f", "Kislak Center"},
    "Harvard (only its catalog record; Repository)" =>
      {%{
         "metadata" => [
           %{
             "label" => %{"@value" => "Repository", "@language" => "en"},
             "value" => "Widener Library"
           },
           %{
             "label" => %{"@value" => "HOLLIS+", "@language" => "en"},
             "value" => ["<a href='http://id.lib.harvard.edu/aleph/006836963/catalog'>x</a>"]
           }
         ]
       }, "http://id.lib.harvard.edu/aleph/006836963/catalog", "Widener Library"},
    "Duke (v3 homepage; provider; a Permalink too)" =>
      {%{
         "homepage" => [
           %{"id" => "https://idn.duke.edu/ark:/87924/r46401092", "format" => "text/html"}
         ],
         "provider" => [%{"label" => %{"en" => ["Duke University Libraries"]}}],
         "metadata" => [
           %{
             "label" => %{"en" => ["Permalink"]},
             "value" => %{"en" => ["https://other.example.edu"]}
           }
         ]
       }, "https://idn.duke.edu/ark:/87924/r46401092", "Duke University Libraries"}
  }

  test "each source's way of naming its page and its archive" do
    for {source, {json, homepage, holding}} <- @sources do
      assert Attribution.of(json) == %{homepage: homepage, holding: holding}, source
    end
  end

  test "an HTML page before other formats; odd values are skipped" do
    json = %{
      "homepage" => [
        %{"id" => "https://x.edu/data.json", "format" => "application/json"},
        %{"id" => "https://x.edu/page", "format" => "text/html"}
      ]
    }

    assert Attribution.of(json).homepage == "https://x.edu/page"

    assert Attribution.of(%{"related" => "https://x.edu/related"}).homepage ==
             "https://x.edu/related"

    # not web addresses, or too long: none
    assert Attribution.of(%{"related" => "mailto:a@x.edu"}).homepage == nil

    assert Attribution.of(%{"related" => "https://x.edu/" <> String.duplicate("a", 2000)}).homepage ==
             nil

    assert Attribution.of(%{"related" => 7}).homepage == nil
    assert Attribution.of(%{"homepage" => [%{"format" => "text/html"}]}).homepage == nil
    assert Attribution.of(%{"rendering" => ["x"]}).homepage == nil
    # an escaped ampersand in a link
    assert Attribution.of(%{
             "metadata" => [
               %{"label" => "Source", "value" => ~s(<a href="https://x.edu/a?b=1&amp;c=2">)}
             ]
           }).homepage ==
             "https://x.edu/a?b=1&c=2"

    # an empty or absurd holding is passed over for the next
    json = %{
      "metadata" => [
        %{"label" => "Repository", "value" => ""},
        %{"label" => "Repository", "value" => String.duplicate("x", 201)},
        %{"label" => "Location", "value" => ["<b>Rauner</b>", nil, 3]}
      ],
      "provider" => ["not an agent"]
    }

    assert Attribution.of(json).holding == "Rauner; 3"
    assert Attribution.of(%{"provider" => ["x"]}).holding == nil

    # Yale's Repository can be a code: its provider's name instead
    assert Attribution.of(%{
             "metadata" => [
               %{"label" => %{"en" => ["Repository"]}, "value" => %{"none" => ["inter"]}}
             ],
             "provider" => [%{"label" => %{"en" => ["Yale Library"]}}]
           }).holding == "Yale Library"

    assert Attribution.of(nil) == %{homepage: nil, holding: nil}
  end

  defp item!(id) do
    Repo.insert!(%Item{id: id, manifest_url: "https://x.edu/#{id}/manifest"})
  end

  test "storing a manifest sets the item's page and archive; refilling reads stored ones only" do
    a = item!("attr-a")
    b = item!("attr-b")
    item!("attr-none")

    body =
      Jason.encode!(%{
        "related" => "https://x.edu/a",
        "metadata" => [%{"label" => "Repository", "value" => "Archive A"}]
      })

    {:ok, _} = ManifestStore.put(a.id, %{url: a.manifest_url, body: body})
    assert %{homepage: "https://x.edu/a", holding: "Archive A"} = Repo.reload!(a)

    # stored but not JSON we can read: nothing set
    {:ok, _} = ManifestStore.put(b.id, %{url: b.manifest_url, body: "not json"})
    assert %{homepage: nil, holding: nil} = Repo.reload!(b)

    # cleared by hand, then refilled from what's stored (no fetching: the
    # item with nothing stored keeps nothing)
    Repo.update_all(Item, set: [homepage: nil, holding: nil])
    assert Attribution.refill_from_stored() == 2
    assert %{homepage: "https://x.edu/a", holding: "Archive A"} = Repo.reload!(a)
    assert %{homepage: nil} = Repo.get!(Item, "attr-none")
  end
end
