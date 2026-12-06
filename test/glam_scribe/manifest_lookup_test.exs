defmodule GlamScribe.ManifestLookupTest do
  use GlamScribe.DataCase, async: true

  import GlamScribe.DatasetFixtures

  alias GlamScribe.ManifestLookup

  doctest ManifestLookup

  describe "candidates/1" do
    test "keeps the URL given first, and its query string" do
      [first | rest] = ManifestLookup.candidates("https://example.org/m?v=2")
      assert first == "https://example.org/m?v=2"
      assert "http://example.org/m?v=2" in rest
      assert "https://example.org/m/?v=2" in rest
    end

    test "keeps an explicit port, and doesn't print a default one" do
      assert "http://example.org:8080/m" in ManifestLookup.candidates(
               "https://example.org:8080/m"
             )

      refute Enum.any?(ManifestLookup.candidates("https://example.org/m"), &(&1 =~ ":443"))
    end

    test "a Figgy manifest is tried under each resource type" do
      uuid = "0b6a2f0e-1111-4c2a-9a3e-5d6f7a8b9c0d"
      url = "https://figgy.princeton.edu/concern/ephemera_folders/#{uuid}/manifest"
      cands = ManifestLookup.candidates(url)

      assert "https://figgy.princeton.edu/concern/scanned_resources/#{uuid}/manifest" in cands

      assert "https://figgy.princeton.edu/concern/scanned_resources/#{uuid}/manifest.json" in cands
    end

    test "other Figgy paths are only respelled, not retyped" do
      url = "https://figgy.princeton.edu/catalog/abc/manifest"
      refute Enum.any?(ManifestLookup.candidates(url), &(&1 =~ "/concern/"))
    end

    test "other hosts' type-like paths aren't rewritten" do
      uuid = "0b6a2f0e-1111-4c2a-9a3e-5d6f7a8b9c0d"
      url = "https://example.org/concern/ephemera_folders/#{uuid}/manifest"
      refute Enum.any?(ManifestLookup.candidates(url), &(&1 =~ "scanned_resources"))
    end
  end

  describe "find_item/2" do
    test "finds by any spelling, and by our own manifest URL on our host only" do
      item = insert_item()
      base = "https://glamscribe.test"

      assert ManifestLookup.find_item(v2_url() <> ".json", base).id == item.id

      assert ManifestLookup.find_item("#{base}/iiif/items/#{item.id}/manifest.json", base).id ==
               item.id

      assert ManifestLookup.find_item(
               "https://elsewhere.test/iiif/items/#{item.id}/manifest.json",
               base
             ) == nil
    end
  end
end
