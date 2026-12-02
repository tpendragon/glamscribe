defmodule GlamScribeWeb.LibraryBrowseLiveTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ecto.Query
  import GlamScribe.LibraryFixtures

  alias GlamScribe.Library
  alias GlamScribe.Library.{Browse, Item, Page}
  alias GlamScribe.{QueryCounter, Repo}

  defp cards(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#items > li")
    |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))
  end

  defp many!(n) do
    for i <- 1..n do
      item!(
        id: "it-#{String.pad_leading("#{i}", 3, "0")}",
        label: "Book #{i}",
        pages: 1,
        inserted_at: NaiveDateTime.add(~N[2026-01-01 00:00:00], i * 60)
      )
    end
  end

  describe "empty states" do
    test "an empty library", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/")
      assert has_element?(view, "#library-empty")
      refute has_element?(view, "#no-results")
      refute has_element?(view, "#library-pagination")
      # the add-items links are admin-only (see library_live_test)
      refute has_element?(view, "#library-admin-actions")
      refute has_element?(view, "#ingest-form")
    end

    test "no matches for a search offers a way back", %{conn: conn} do
      item!(label: "Annals")
      {:ok, view, _} = live(conn, ~p"/?q=zzz")
      assert has_element?(view, "#no-results", "zzz")
      refute has_element?(view, "#library-empty")
      assert cards(view) == []

      view |> element("#no-results a") |> render_click()
      assert_patch(view, ~p"/")
      assert length(cards(view)) == 1
    end
  end

  describe "cards" do
    test "thumbnail from the IIIF service, sized and lazy; progress and state", %{conn: conn} do
      item!(id: "a", label: "Annals", pages: 4, done: 1, language: "Latin; Greek")
      item!(id: "b", label: "Bestiary", pages: 2, done: 2)
      item!(id: "c", label: "Codex", pages: 3)

      {:ok, view, _} = live(conn, ~p"/")

      img =
        "#items-a img[src='https://iiif.example.org/iiif/2/a-0/full/!200,250/0/default.jpg']" <>
          "[loading=lazy][width='167'][height='250']"

      assert has_element?(view, img)

      assert has_element?(
               view,
               "#items-a [role=progressbar][aria-valuemax='4'][aria-valuenow='1']"
             )

      assert has_element?(view, "#items-a", "1 of 4 pages")
      assert has_element?(view, "#items-a", "25%")
      assert has_element?(view, "#items-a", "Latin")
      assert has_element?(view, "#items-b", "Transcribed")
      assert has_element?(view, "#items-c", "Waiting")
      assert has_element?(view, "#items-a a[href='/items/a']")
      assert has_element?(view, "#library-totals", "3")
    end
  end

  describe "URL-driven state" do
    setup do
      item!(id: "v1", label: "A Voyage to Arabia", language: "English", pages: 2, done: 2)
      item!(id: "v2", label: "Voyage autour du monde", language: "French", pages: 2, done: 1)
      item!(id: "s1", label: "Sermons", language: "English", pages: 2)
      :ok
    end

    test "params set the form, tabs and results", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/?q=voyage&lang=English&sort=title&status=done")
      assert cards(view) == ["items-v1"]
      assert has_element?(view, "#library-search[value='voyage']")
      assert has_element?(view, "#library-lang option[selected][value='English']")
      assert has_element?(view, "#library-sort option[selected][value='title']")
      assert has_element?(view, "#status-done[aria-current='page']")
      refute has_element?(view, "#status-all[aria-current]")
      assert has_element?(view, "#clear-filters")
      assert has_element?(view, "#clear-search")
    end

    test "garbage params fall back to defaults", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/?status=nope&sort=nope&after=%%%")
      assert length(cards(view)) == 3
      assert has_element?(view, "#status-all[aria-current='page']")
      refute has_element?(view, "#clear-filters")
    end

    test "typing a search patches the URL and resets the stream", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/")
      assert length(cards(view)) == 3

      view |> form("#library-filters", %{"q" => "voyage"}) |> render_change()
      assert_query(view, "q=voyage")
      assert Enum.sort(cards(view)) == ["items-v1", "items-v2"]
      refute has_element?(view, "#items-s1")
    end

    test "each filter control round-trips into the URL", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/")

      view |> form("#library-filters", %{"lang" => "French"}) |> render_change()
      assert_query(view, "lang=French")
      assert cards(view) == ["items-v2"]

      view
      |> form("#library-filters", %{"lang" => "English", "sort" => "progress"})
      |> render_change()

      assert_query(view, "lang=English&sort=progress")
      assert cards(view) == ["items-v1", "items-s1"]

      view |> element("#status-waiting") |> render_click()
      assert_query(view, "status=waiting&lang=English&sort=progress")
      assert cards(view) == ["items-s1"]
      # the status survives the next form change (hidden input)
      view |> form("#library-filters", %{"q" => "serm"}) |> render_change()
      assert_query(view, "q=serm&status=waiting&lang=English&sort=progress")
      assert cards(view) == ["items-s1"]

      view |> element("#clear-filters") |> render_click()
      assert_query(view, "sort=progress")
      assert length(cards(view)) == 3
    end

    test "status tabs show counts for the current search", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/?q=voyage")
      assert has_element?(view, "#status-all", "2")
      assert has_element?(view, "#status-done", "1")
      assert has_element?(view, "#status-in_progress", "1")
      assert has_element?(view, "#status-waiting", "0")

      view |> element("#status-in_progress") |> render_click()
      assert_query(view, "q=voyage&status=in_progress")
      assert cards(view) == ["items-v2"]
    end

    test "an unchanged form doesn't re-query", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/?q=voyage")

      {_, queries} =
        QueryCounter.count(fn ->
          view |> form("#library-filters", %{"q" => " voyage "}) |> render_change()
        end)

      assert queries == []
    end
  end

  describe "pagination" do
    test "next and previous pages, linkable", %{conn: conn} do
      many!(Browse.per_page() + 2)
      {:ok, view, _} = live(conn, ~p"/")
      assert length(cards(view)) == Browse.per_page()
      assert has_element?(view, "#page-prev[aria-disabled]")

      view |> element("#page-next") |> render_click()
      {path, _flash} = assert_redirect_or_patch(view)
      assert path =~ "after="
      assert cards(view) == ["items-it-002", "items-it-001"]
      assert has_element?(view, "#page-next[aria-disabled]")

      # the URL alone reproduces the page
      {:ok, view2, _} = live(conn, path)
      assert cards(view2) == ["items-it-002", "items-it-001"]

      view |> element("#page-prev") |> render_click()
      assert length(cards(view)) == Browse.per_page()
      assert hd(cards(view)) == "items-it-026"
    end

    test "changing a filter drops the cursor", %{conn: conn} do
      many!(Browse.per_page() + 2)
      first = Browse.list(Browse.parse(%{}))
      {:ok, view, _} = live(conn, ~p"/?after=#{first.next}")
      assert length(cards(view)) == 2

      view |> form("#library-filters", %{"sort" => "title"}) |> render_change()
      assert_query(view, "sort=title")
      assert length(cards(view)) == Browse.per_page()
    end

    test "paging is two queries at most; counts are reused", %{conn: conn} do
      many!(2 * Browse.per_page())
      {:ok, view, _} = live(conn, ~p"/")

      {_, queries} = QueryCounter.count(fn -> view |> element("#page-next") |> render_click() end)
      # just the page of items: tab counts don't change when paging
      assert length(queries) == 1

      {_, queries} =
        QueryCounter.count(fn ->
          view |> form("#library-filters", %{"q" => "book"}) |> render_change()
        end)

      # items + counts for the new search
      assert length(queries) == 2
    end
  end

  # the patched URL's params, order-independent
  defp assert_query(view, expected) do
    %URI{path: "/", query: query} = URI.parse(assert_patch(view))
    assert URI.decode_query(query || "") == URI.decode_query(expected)
  end

  defp assert_redirect_or_patch(view) do
    path = assert_patch(view)
    {path, nil}
  end

  describe "query count" do
    test "a full page load doesn't grow with the number of items", %{conn: conn} do
      for i <- 1..30, do: item!(pages: 5, done: rem(i, 6), language: "English")

      {{:ok, _view, _}, queries} = QueryCounter.count(fn -> live(conn, ~p"/") end)
      # dead render + connected mount: languages, collections, institutions,
      # items page, counts — each twice
      assert length(queries) == 10
    end
  end

  describe "live updates" do
    test "a visible item re-renders in place; hidden ones only recount", %{conn: conn} do
      item = item!(id: "a", label: "Annals", pages: 2)
      {:ok, view, _} = live(conn, ~p"/")
      assert has_element?(view, "#items-a", "Waiting")

      Repo.update_all(from(p in Page, where: p.item_id == "a"), set: [status: "done"])
      Library.broadcast(item.id, {:item_updated, item.id})
      assert has_element?(view, "#items-a", "Transcribed")

      # becoming a hidden gold holder removes it
      Repo.update_all(from(i in Item, where: i.id == "a"), set: [status: "gold"])
      Library.broadcast(item.id, {:item_updated, item.id})
      refute has_element?(view, "#items-a")

      # recount fires once for a burst of updates
      send(view.pid, :recount)
      refute has_element?(view, "#items-a")
      assert has_element?(view, "#status-all", "0")
    end

    test "items off the page only recount; page-level updates are ignored", %{conn: conn} do
      item!(id: "a", label: "Annals", pages: 1)
      {:ok, view, _} = live(conn, ~p"/")

      # a new item appears in the counts but not as a card until navigation
      item!(id: "z", label: "Zodiac", pages: 1, done: 1)
      send(view.pid, {:item_updated, "z"})
      send(view.pid, {:page_updated, "a", 1})
      send(view.pid, :recount)
      refute has_element?(view, "#items-z")
      assert has_element?(view, "#status-all", "2")
    end
  end

  describe "page counts" do
    test "a finished one-page item says 1 page", %{conn: conn} do
      item!(id: "one", label: "Leaf", pages: 1, done: 1)
      {:ok, view, _} = live(conn, ~p"/")
      assert has_element?(view, "#items-one", "1 page")
      refute has_element?(view, "#items-one", "1 pages")
    end

    test "delimit/1 groups thousands and treats missing counts as zero" do
      assert GlamScribeWeb.LibraryLive.delimit(1_234_567) == "1,234,567"
      assert GlamScribeWeb.LibraryLive.delimit(nil) == "0"
    end
  end

  describe "collection filter" do
    test "hidden until a collection exists, then filters and round-trips", %{conn: conn} do
      a = item!(id: "col-a", label: "In the collection", pages: 1)
      item!(id: "col-b", label: "Not in it", pages: 1)

      {:ok, view, _} = live(conn, ~p"/")
      refute has_element?(view, "#library-collection")

      c =
        Repo.insert!(%GlamScribe.Library.Collection{
          slug: "ethiopic_manuscripts",
          title: "Ethiopic Manuscripts",
          filter: "Ethiopic Manuscripts",
          source_url: "https://digital-collections.princeton.edu/collections/ethiopic_manuscripts"
        })

      Repo.insert!(%GlamScribe.Library.CollectionItem{collection_id: c.id, item_id: a.id})

      {:ok, view, _} = live(conn, ~p"/")
      assert has_element?(view, "#library-collection option[value='ethiopic_manuscripts']")

      view
      |> form("#library-filters", %{"collection" => "ethiopic_manuscripts"})
      |> render_change()

      assert_query(view, "collection=ethiopic_manuscripts")
      assert cards(view) == ["items-col-a"]

      view |> element("#clear-filters") |> render_click()
      assert length(cards(view)) == 2
    end
  end
end
