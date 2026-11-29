defmodule OcrRunner.CollectionsTest do
  use OcrRunner.DataCase, async: false
  use OcrRunner.HTTPStub
  use Oban.Testing, repo: OcrRunner.Repo

  @moduletag :capture_log

  alias OcrRunner.{Collections, Library}
  alias OcrRunner.DigitalCollectionsStub, as: Stub
  alias OcrRunner.Library.{Collection, CollectionItem, Item, Page}
  alias OcrRunner.Workers.IngestCollection

  setup do
    Stub.install()

    # two items per search page, so the fixtures span three pages
    prev = Application.get_env(:ocr_runner, OcrRunner.DigitalCollections)

    Application.put_env(
      :ocr_runner,
      OcrRunner.DigitalCollections,
      Keyword.put(prev || [], :per_page, 2)
    )

    on_exit(fn -> Application.put_env(:ocr_runner, OcrRunner.DigitalCollections, prev) end)
    :ok
  end

  defp queue! do
    {:ok, c} = Collections.queue("ethiopic_manuscripts")
    c
  end

  defp run_job(c, extra \\ %{}),
    do: perform_job(IngestCollection, Map.merge(%{"collection_id" => c.id}, extra))

  defp figgy_requests do
    receive_all()
    |> Enum.filter(&match?({:stub_request, "figgy.princeton.edu", _, _}, &1))
  end

  defp receive_all(acc \\ []) do
    receive do
      {:stub_request, _, _, _} = m -> receive_all([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "queue/1" do
    test "records the collection and enqueues a job" do
      c = queue!()

      assert %Collection{
               slug: "ethiopic_manuscripts",
               title: "Ethiopic Manuscripts & Scrolls",
               filter: "Ethiopic Manuscripts & Scrolls",
               status: "queued",
               item_count: 5,
               next_page: 1
             } = c

      assert_enqueued(worker: IngestCollection, args: %{collection_id: c.id}, queue: :collections)
    end

    test "queueing twice keeps one collection and one waiting job" do
      c = queue!()

      assert {:ok, %{id: id}} =
               Collections.queue(
                 "https://digital-collections.princeton.edu/collections/ethiopic_manuscripts"
               )

      assert id == c.id
      assert Collections.count() == 1
      assert [_] = all_enqueued(worker: IngestCollection)
    end

    test "errors leave nothing behind" do
      assert Collections.queue("no-such-collection") == {:error, :not_found}
      assert Collections.queue("https://example.org/x") == {:error, :unsupported_host}
      assert Collections.count() == 0
      refute_enqueued(worker: IngestCollection)
    end

    test "an empty collection isn't queued" do
      Stub.install(
        collection: "collection_no_count.html",
        search: fn _ -> {200, Stub.fixture("search_empty.html")} end
      )

      assert Collections.queue("ethiopic_manuscripts") == {:error, :empty}
      assert Collections.count() == 0
      refute_enqueued(worker: IngestCollection)
    end

    test "broadcasts the queued collection" do
      Collections.subscribe()
      c = queue!()
      assert_receive {:collection_updated, %Collection{id: id, status: "queued"}}
      assert id == c.id
    end
  end

  describe "the IngestCollection job" do
    test "pages through the collection, ingesting and linking every item" do
      Collections.subscribe()
      c = queue!()

      assert :ok = run_job(c)

      c = Repo.get!(Collection, c.id)
      assert c.status == "done"
      assert c.next_page == 4
      assert c.completed_at
      assert c.error == nil
      # page 2 repeats item 2 (already ingested by then)
      assert {c.ingested_count, c.skipped_count, c.failed_count} == {4, 1, 0}
      assert Collection.percent(c) == 100

      assert Enum.sort(Repo.all(from i in Item, select: i.id)) == Stub.ids()
      assert Library.collection_item_ids(c.id) == Stub.ids()

      # the existing per-item flow: pages created and offered to volunteers
      assert Repo.aggregate(from(p in Page, where: p.status == "offered"), :count) == 4 * 3

      assert_receive {:collection_updated, %Collection{status: "running"}}
      assert_receive {:collection_updated, %Collection{status: "done"}}

      # each item's source manifest was stored as it was ingested
      assert Repo.aggregate(OcrRunner.IIIF.ItemManifest, :count) == 4

      # and the collection's bulk download is due now, not after the debounce
      assert [export] = all_enqueued(worker: OcrRunner.Workers.ExportCollection)
      assert export.args == %{"collection_id" => c.id}
      assert DateTime.compare(export.scheduled_at, DateTime.utc_now()) != :gt
    end

    test "re-queueing a finished collection skips items already present" do
      c = queue!()
      :ok = run_job(c)
      receive_all()

      {:ok, c2} = Collections.queue("ethiopic_manuscripts")
      assert c2.id == c.id
      assert {c2.status, c2.next_page, c2.ingested_count, c2.skipped_count} == {"queued", 1, 0, 0}
      assert c2.completed_at == nil

      :ok = run_job(c2)
      c2 = Repo.get!(Collection, c.id)

      assert {c2.status, c2.ingested_count, c2.skipped_count, c2.failed_count} ==
               {"done", 0, 5, 0}

      assert figgy_requests() == []
      assert Repo.aggregate(Item, :count) == 4
      assert Repo.aggregate(CollectionItem, :count) == 4
    end

    test "items already in the library are linked without fetching their manifests" do
      [first | _] = Stub.ids()
      Repo.insert!(%Item{id: first, label: "Existing", manifest_url: "https://x/manifest"})

      c = queue!()
      :ok = run_job(c)

      c = Repo.get!(Collection, c.id)
      assert {c.ingested_count, c.skipped_count} == {3, 2}
      assert first in Library.collection_item_ids(c.id)
      assert Repo.get!(Item, first).label == "Existing"
      refute Enum.any?(figgy_requests(), fn {_, _, path, _} -> path =~ first end)
    end

    test "an item whose manifest can't be fetched is counted and skipped over" do
      missing = Enum.at(Stub.ids(), 2)
      Stub.install(missing: [missing])

      c = queue!()
      :ok = run_job(c)

      c = Repo.get!(Collection, c.id)
      assert {c.status, c.ingested_count, c.failed_count} == {"done", 3, 1}
      refute missing in Library.collection_item_ids(c.id)
      refute Repo.get(Item, missing)
    end

    test "a crash while ingesting an item counts as a failure" do
      bad = Enum.at(Stub.ids(), 0)

      # a manifest with a sequence that isn't a map makes the parser raise
      OcrRunner.HTTPStub.stub(fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)

        cond do
          conn.host == "figgy.princeton.edu" ->
            Req.Test.json(conn, %{"@id" => "x", "sequences" => [%{"canvases" => [1]}]})

          conn.request_path == "/search" ->
            Req.Test.html(conn, ~s(View 1 Results <a href="/item/#{bad}">x</a>))

          true ->
            Req.Test.html(conn, Stub.fixture("collection.html"))
        end
      end)

      c = queue!()
      :ok = run_job(c)
      c = Repo.get!(Collection, c.id)
      assert {c.status, c.ingested_count, c.failed_count, c.item_count} == {"done", 0, 1, 1}
    end

    test "a failed search page is retried from where it stopped" do
      Stub.install(search: fn page -> if page == 2, do: {500, "oops"} end)
      c = queue!()

      assert {:error, "search page 2: HTTP 500"} = run_job(c)
      c = Repo.get!(Collection, c.id)
      assert {c.status, c.next_page, c.ingested_count} == {"error", 2, 2}
      assert c.error =~ "HTTP 500"

      # the site recovers; the retry starts at page 2
      Stub.install()
      receive_all()
      assert :ok = run_job(c)

      requests = receive_all()
      refute Enum.any?(requests, &match?({:stub_request, _, "/search", %{"page" => "1"}}, &1))
      c = Repo.get!(Collection, c.id)
      assert {c.status, c.error, c.ingested_count, c.skipped_count} == {"done", nil, 4, 1}
    end

    test "re-queueing a failed collection resumes instead of restarting" do
      Stub.install(search: fn page -> if page == 2, do: {500, "oops"} end)
      c = queue!()
      {:error, _} = run_job(c)

      Stub.install()
      {:ok, c} = Collections.queue("ethiopic_manuscripts")
      assert {c.next_page, c.ingested_count, c.error} == {2, 2, nil}
    end

    test "a job handles a chunk of pages, then hands over to a continuation" do
      c = queue!()
      Repo.delete_all(Oban.Job)

      assert :ok = run_job(c, %{"max_pages" => 1})
      c = Repo.get!(Collection, c.id)
      assert {c.status, c.next_page} == {"running", 2}
      assert_enqueued(worker: IngestCollection, args: %{collection_id: c.id, max_pages: 1})

      :ok = run_job(c, %{"max_pages" => 1})
      :ok = run_job(c, %{"max_pages" => 1})
      assert Repo.get!(Collection, c.id).status == "done"
    end

    test "a job for a deleted collection is cancelled" do
      assert {:cancel, :collection_not_found} =
               perform_job(IngestCollection, %{"collection_id" => -1})
    end

    test "the run stops on an empty page when the last page was full" do
      Stub.install(
        search: fn page -> if page == 3, do: {200, Stub.fixture("search_empty.html")} end
      )

      c = queue!()
      :ok = run_job(c)
      c = Repo.get!(Collection, c.id)
      # the empty page reports no total, so the count from the site stays
      assert {c.status, c.next_page, c.item_count} == {"done", 3, 5}
    end

    test "runs on the collections queue with a timeout" do
      assert IngestCollection.timeout(%Oban.Job{}) == :timer.hours(2)
      assert %{queue: "collections"} = IngestCollection.new(%{collection_id: 1}).changes
    end
  end

  describe "Library.list_collections/0" do
    test "collections with item and page counts; an item can be in several" do
      c = queue!()
      :ok = run_job(c)

      other =
        Repo.insert!(%Collection{
          slug: "other",
          title: "Another",
          filter: "Another",
          item_count: 1
        })

      [first | _] = Stub.ids()
      Repo.insert!(%CollectionItem{collection_id: other.id, item_id: first})
      Repo.update_all(from(p in Page, where: p.item_id == ^first), set: [status: "done"])
      Repo.update_all(from(i in Item, where: i.id == ^first), set: [status: "done"])

      empty = Repo.insert!(%Collection{slug: "empty", title: "Zzz", filter: "Zzz"})

      assert [
               %Collection{id: id1, items: 1, items_done: 1, pages: 3, pages_done: 3},
               %Collection{id: id2, items: 4, items_done: 1, pages: 12, pages_done: 3},
               %Collection{id: id3, items: 0, items_done: 0, pages: 0, pages_done: 0}
             ] = Library.list_collections()

      assert {id1, id2, id3} == {other.id, c.id, empty.id}

      assert Repo.preload(Repo.get!(Item, first), :collections).collections
             |> Enum.map(& &1.slug)
             |> Enum.sort() ==
               ["ethiopic_manuscripts", "other"]
    end
  end

  describe "helpers" do
    test "Collection.percent/1 and processed/1" do
      c = %Collection{item_count: 10, ingested_count: 2, skipped_count: 1, failed_count: 1}
      assert Collection.processed(c) == 4
      assert Collection.percent(c) == 40
      assert Collection.percent(%{c | item_count: 0}) == 0
      assert Collection.percent(%{c | item_count: 2}) == 100
      assert Collection.percent(%{c | status: "done"}) == 100
      assert "running" in Collection.statuses()
    end

    test "Collection changeset validates" do
      refute Collection.changeset(%Collection{}, %{}).valid?
      refute Collection.changeset(%Collection{}, %{slug: "a", filter: "A", status: "?"}).valid?
    end

    test "error_message/1" do
      assert Collections.error_message(:not_found) == "collection not found"
      assert Collections.error_message(:empty) =~ "no items"
      assert Collections.error_message(:blank) =~ "enter"
      assert Collections.error_message(:invalid_input) =~ "not a collection"
      assert Collections.error_message(:unsupported_host) =~ "digital-collections"
      assert Collections.error_message({:http, 502}) == "HTTP 502"
      assert Collections.error_message(%Req.TransportError{reason: :timeout}) =~ "timeout"
      assert Collections.error_message("x") == "x"
      assert Collections.error_message({:weird, 1}) == "{:weird, 1}"
    end

    test "get_by_slug/1 and list/0" do
      assert Collections.get_by_slug("ethiopic_manuscripts") == nil
      c = queue!()
      assert Collections.get_by_slug("ethiopic_manuscripts").id == c.id
      assert [%{id: id}] = Collections.list()
      assert id == c.id
    end
  end
end
