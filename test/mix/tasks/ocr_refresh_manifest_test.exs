defmodule Mix.Tasks.Ocr.RefreshManifestTest do
  # global Req stub and Mix shell
  use GlamScribe.DataCase, async: false
  use GlamScribe.HTTPStub

  import GlamScribe.DatasetFixtures
  import GlamScribe.TaskHelpers

  alias Mix.Tasks.Ocr.RefreshManifest
  alias GlamScribe.HTTPStub
  alias GlamScribe.IIIF.ManifestStore

  setup do
    capture_shell()
    ManifestStore.clear_failures()
    :ok
  end

  test "refreshes the given items, and --missing fetches items without one" do
    stored = insert_item()
    _missing = insert_item(id: "m-item", manifest_url: "https://example.org/m-item/manifest")

    _gold =
      insert_item(id: "g-item", manifest_url: "https://example.org/g/manifest", status: "gold")

    {:ok, paths} = Agent.start_link(fn -> [] end)

    HTTPStub.stub(fn conn ->
      Agent.update(paths, &[conn.request_path | &1])
      Req.Test.json(conn, %{"items" => []})
    end)

    RefreshManifest.run([stored.id])
    assert shell_text() =~ "#{stored.id}: {:ok, :stored}"

    RefreshManifest.run(["--missing", "--delay-ms", "0"])
    assert shell_text() =~ "m-item: {:ok, :stored}"
    assert ManifestStore.get("m-item")
    refute ManifestStore.get("g-item")
    assert length(Agent.get(paths, & &1)) == 2

    # nothing left to fetch
    RefreshManifest.run(["--missing"])
    assert shell_text() == ""
  end

  test "pauses between items with --missing" do
    insert_item(id: "a-item", manifest_url: "https://example.org/a/manifest")
    insert_item(id: "b-item", manifest_url: "https://example.org/b/manifest")
    HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
    RefreshManifest.run(["--missing", "--delay-ms", "1"])
    assert shell_text() =~ "b-item: {:error, {:http, 404}}"
  end

  test "usage errors" do
    assert_raise Mix.Error, ~r/usage/, fn -> RefreshManifest.run([]) end
    assert_raise Mix.Error, ~r/usage/, fn -> RefreshManifest.run(["--bogus"]) end
    assert_raise Mix.Error, ~r/no item nope/, fn -> RefreshManifest.run(["nope"]) end
  end
end
