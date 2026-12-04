defmodule GlamScribe.LibraryDispatchTest do
  use GlamScribe.DataCase, async: true
  use GlamScribe.HTTPStub

  alias GlamScribe.{HTTPStub, Library, Repo}
  alias GlamScribe.Library.Page

  test "reprocess_item/2 offers the pages to volunteers again with the new pipeline" do
    item = GlamScribe.LibraryFixtures.item!(pages: 1)
    Repo.update_all(Page, set: [status: "done", text: "old"])

    Library.reprocess_item(item.id, "browser-lighton3-1b")

    p = Repo.get_by!(Page, item_id: item.id)
    assert p.status == "offered"
    assert p.route["pipeline"] == "browser-lighton3-1b"
  end

  test "ingest/2 with :pages offers only the selected canvases" do
    manifest = File.read!(Path.expand("../support/fixtures/manifest_v2.json", __DIR__))
    url = "https://example.org/iiif/book/manifest"
    HTTPStub.stub(&Req.Test.json(&1, Jason.decode!(manifest)))

    [first | _] = GlamScribe.IIIF.parse(Jason.decode!(manifest), url).canvases

    assert {:ok, item} = Library.ingest(url, pages: [first.index], replication: 2)
    assert item.pipeline == "auto"
    pages = Repo.all(from p in Page, where: p.item_id == ^item.id)
    assert length(pages) == 3
    [offered] = Enum.filter(pages, &(&1.status == "offered"))
    assert %{canvas_index: i, replication: 2} = offered
    assert i == first.index
  end
end
