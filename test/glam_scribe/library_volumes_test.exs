defmodule GlamScribe.LibraryVolumesTest do
  @moduledoc """
  Multi-volume works (a IIIF Collection of volume manifests) are ingested
  volume by volume, labelled with the work's title; items can be deleted.
  """
  use GlamScribe.DataCase, async: true
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  alias GlamScribe.{HTTPStub, IIIF, Library, Repo}
  alias GlamScribe.Library.{Collection, CollectionItem, Item, Page}
  alias GlamScribe.Workers.ExportCollection

  @figgy "https://figgy.princeton.edu/concern/scanned_resources"
  @work "f9ed1479-8e8b-4d7d-ad5f-363704a3c96f"
  @vol1 "84993813-45aa-4b20-b9bd-1be55bb9d4d9"
  @vol2 "145ad78c-c8a7-467b-857a-b3c665914283"

  defp fixture, do: File.read!("test/support/fixtures/manifest_v2.json") |> Jason.decode!()

  defp volume(id, label),
    do: fixture() |> Map.merge(%{"@id" => "#{@figgy}/#{id}/manifest", "label" => label})

  # Figgy's shape: the work is a sc:Collection of its volumes' manifests
  defp collection(manifests) do
    %{
      "@context" => "http://iiif.io/api/presentation/2/context.json",
      "@type" => "sc:Collection",
      "@id" => "#{@figgy}/#{@work}/manifest",
      "label" => "Streets in the moon / by Archibald MacLeish.",
      "manifests" => manifests
    }
  end

  defp vol_ref(id, label),
    do: %{
      "@id" => "#{@figgy}/#{id}/manifest?flatten=true",
      "@type" => "sc:Manifest",
      "label" => label
    }

  defp stub_work(opts \\ []) do
    test = self()

    HTTPStub.stub(fn conn ->
      send(test, {:fetched, conn.request_path})

      cond do
        conn.request_path =~ @work ->
          Req.Test.json(conn, collection([vol_ref(@vol1, "Copy 4"), vol_ref(@vol2, "Copy 1")]))

        conn.request_path =~ @vol1 ->
          Req.Test.json(conn, volume(@vol1, "Copy 4"))

        conn.request_path =~ @vol2 and opts[:vol2] == :missing ->
          Plug.Conn.send_resp(conn, 404, "gone")

        conn.request_path =~ @vol2 ->
          Req.Test.json(conn, volume(@vol2, "Copy 1"))
      end
    end)
  end

  describe "IIIF.fetch_manifest/2" do
    test "a v2 collection of manifests is a multi-volume work" do
      stub_work()

      assert {:error, {:multi_volume, %{label: work, volumes: [v1, v2]}}} =
               IIIF.fetch_manifest("#{@figgy}/#{@work}/manifest")

      assert work == "Streets in the moon / by Archibald MacLeish."
      assert v1 =~ @vol1 and v2 =~ @vol2
    end

    test "v3 collections too; empty collections and other JSON aren't manifests" do
      v3 = %{
        "type" => "Collection",
        "label" => %{"en" => ["A work"]},
        "items" => [
          %{"type" => "Manifest", "id" => "https://example.org/v1"},
          %{"type" => "Collection", "id" => "https://example.org/nested"}
        ]
      }

      assert IIIF.volumes(v3) == ["https://example.org/v1"]
      assert IIIF.volumes(%{"manifests" => [%{"label" => "no id"}]}) == []
      assert IIIF.volumes(%{"items" => []}) == nil
      assert IIIF.volumes(%{"collections" => [%{"@id" => "https://example.org/c"}]}) == []

      assert IIIF.volumes(%{
               "members" => [
                 %{"@type" => "sc:Manifest", "@id" => "https://example.org/m"},
                 %{"@type" => "sc:Collection", "@id" => "https://example.org/c"}
               ]
             }) == ["https://example.org/m"]

      for {body, want} <- [
            {%{"manifests" => []}, {:error, :not_a_manifest}},
            {%{"hello" => "world"}, {:error, :not_a_manifest}},
            {v3,
             {:error,
              {:multi_volume,
               %{
                 label: "A work",
                 volumes: ["https://example.org/v1"],
                 collections: ["https://example.org/nested"]
               }}}}
          ] do
        HTTPStub.stub(&Req.Test.json(&1, body))
        assert IIIF.fetch_manifest("https://example.org/x/manifest") == want
      end
    end
  end

  describe "Library.ingest_all/2" do
    test "ingests every volume, labelled with the work's title" do
      stub_work()

      assert {:ok, [v1, v2]} = Library.ingest_all(@work)
      assert v1.id == @vol1 and v2.id == @vol2
      assert v1.label == "Streets in the moon / by Archibald MacLeish. — Copy 4"
      assert v2.label == "Streets in the moon / by Archibald MacLeish. — Copy 1"
      assert v1.manifest_url =~ "#{@vol1}/manifest"
      assert Repo.aggregate(from(p in Page, where: p.status == "offered"), :count) == 6
    end

    test "volumes already in the library keep their progress; only the label changes" do
      stub_work()
      Repo.insert!(%Item{id: @vol1, label: "Copy 4", manifest_url: "x", status: "done"})

      Repo.insert!(%Item{
        id: @vol2,
        label: "Streets in the moon / by Archibald MacLeish. — Copy 1",
        manifest_url: "y"
      })

      Library.subscribe(@vol1)

      assert {:ok, [v1, v2]} = Library.ingest_all(@work)
      assert v1.label == "Streets in the moon / by Archibald MacLeish. — Copy 4"
      assert Repo.get!(Item, @vol1).status == "done"
      assert v2.label == "Streets in the moon / by Archibald MacLeish. — Copy 1"
      assert_received {:item_updated, @vol1}
      # neither volume's manifest was fetched again
      refute_received {:fetched, "/concern/scanned_resources/" <> @vol1 <> _}
      refute_received {:fetched, "/concern/scanned_resources/" <> @vol2 <> _}
    end

    test "a collection of collections isn't ingested here" do
      HTTPStub.stub(&Req.Test.json(&1, %{"collections" => [%{"@id" => "https://example.org/c"}]}))

      assert {:error, msg} = Library.ingest_all("https://example.org/top/manifest")
      assert msg =~ "collection of collections"
    end

    test "a volume that can't be fetched stops the work, naming it" do
      stub_work(vol2: :missing)

      assert {:error, {:volume, url, {:http, 404}}} = Library.ingest_all(@work)
      assert url =~ @vol2
      assert Repo.get(Item, @vol1)
    end

    test "a single manifest is a one-item list; errors pass through" do
      HTTPStub.stub(&Req.Test.json(&1, fixture()))
      assert {:ok, [%Item{}]} = Library.ingest_all("https://example.org/iiif/book/manifest")

      HTTPStub.stub(&Plug.Conn.send_resp(&1, 500, "down"))

      assert {:error, {:http, 500}} =
               Library.ingest_all("https://example.org/iiif/other/manifest")
    end

    test "a collection run that meets a multi-volume work takes in every volume" do
      stub_work()
      c = Repo.insert!(%Collection{slug: "pd", title: "Public domain", filter: "pd"})

      assert GlamScribe.Collections.ingest_batch(c, [@work]) == {2, 0, 0}

      linked = Repo.all(from ci in CollectionItem, select: ci.item_id) |> Enum.sort()
      assert linked == Enum.sort([@vol1, @vol2])
    end

    test "volume_label/2" do
      assert Library.volume_label("Copy 4", "Work") == "Work — Copy 4"
      assert Library.volume_label("Work, vol. 2", "Work") == "Work, vol. 2"
      assert Library.volume_label(nil, "Work") == "Work"
      assert Library.volume_label("Copy 4", nil) == "Copy 4"
    end
  end

  describe "Library.delete_item/1" do
    test "removes the item, its pages and memberships, and re-exports its collections" do
      item = GlamScribe.LibraryFixtures.item!(pages: 2)
      other = GlamScribe.LibraryFixtures.item!(pages: 1)
      c = Repo.insert!(%Collection{slug: "c", title: "C", filter: "C"})

      for i <- [item, other],
          do: Repo.insert!(%CollectionItem{collection_id: c.id, item_id: i.id})

      Library.subscribe()

      assert {:ok, %Item{}} = Library.delete_item(item.id)

      refute Repo.get(Item, item.id)
      assert Repo.all(from p in Page, where: p.item_id == ^item.id) == []
      assert [%{item_id: kept}] = Repo.all(CollectionItem)
      assert kept == other.id
      assert_enqueued(worker: ExportCollection, args: %{collection_id: c.id})
      assert_received {:item_deleted, id} when id == item.id

      assert Library.delete_item(item.id) == {:error, :not_found}
    end
  end
end
