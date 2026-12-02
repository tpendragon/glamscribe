defmodule GlamScribe.LibraryBrowseTest do
  use GlamScribe.DataCase, async: true

  import GlamScribe.LibraryFixtures

  alias GlamScribe.Library.{Browse, Item, Page}
  alias GlamScribe.QueryCounter

  defp f(overrides \\ %{}), do: Map.merge(Browse.parse(%{}), overrides)
  defp ids(%{entries: entries}), do: Enum.map(entries, & &1.id)

  # n items, inserted a minute apart (item 1 oldest)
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

  describe "parse/1 and to_params/1" do
    test "defaults and normalisation" do
      assert Browse.parse(%{}) ==
               %{
                 q: "",
                 status: nil,
                 lang: nil,
                 collection: nil,
                 institution: nil,
                 sort: "recent",
                 after: nil,
                 before: nil
               }

      assert %{q: "voyage", status: "done", lang: "French", sort: "title"} =
               Browse.parse(%{
                 "q" => "  voyage ",
                 "status" => "done",
                 "lang" => "French",
                 "sort" => "title"
               })

      # unknown values fall back
      assert %{status: nil, sort: "recent", lang: nil} =
               Browse.parse(%{"status" => "bogus", "sort" => "random", "lang" => ""})

      assert %{q: ""} = Browse.parse(%{"q" => ["array"]})
      assert String.length(Browse.parse(%{"q" => String.duplicate("a", 500)}).q) == 200
    end

    test "round-trips through URL params, omitting defaults" do
      assert Browse.to_params(f()) == []

      full =
        f(%{
          q: "a b",
          status: "in_progress",
          lang: "Arabic; Persian",
          institution: "yale.edu",
          sort: "progress",
          after: "c"
        })

      params = Browse.to_params(full)
      assert params[:sort] == "progress"

      assert params
             |> Map.new(fn {k, v} -> {to_string(k), v} end)
             |> Browse.parse() == full

      # through an actual query string too
      assert params |> URI.encode_query() |> URI.decode_query() |> Browse.parse() == full
    end

    test "filtered?/1" do
      refute Browse.filtered?(f(%{sort: "title", after: "x"}))
      assert Browse.filtered?(f(%{q: "x"}))
      assert Browse.filtered?(f(%{status: "done"}))
      assert Browse.filtered?(f(%{lang: "Latin"}))
    end
  end

  describe "pages_done trigger" do
    test "follows page status changes from any code path" do
      item = item!(pages: 3, done: 1)
      assert item.pages_done == 1
      assert item.ocr_state == "in_progress"
      assert item.progress_bp == 3333

      page = Repo.get_by!(Page, item_id: item.id, canvas_index: 1)
      Repo.update!(Page.changeset(page, %{status: "done"}))
      Repo.update_all(from(p in Page, where: p.item_id == ^item.id), set: [status: "done"])
      assert %{pages_done: 3, ocr_state: "done", progress_bp: 10_000} = Repo.get!(Item, item.id)

      # re-opening a page (re-OCR) takes it back out
      Repo.update!(Page.changeset(page |> Map.put(:status, "done"), %{status: "queued"}))
      assert %{pages_done: 2, ocr_state: "in_progress"} = Repo.get!(Item, item.id)

      # an update that keeps the status doesn't double count
      Repo.update_all(from(p in Page, where: p.item_id == ^item.id and p.status == "done"),
        set: [text: "again"]
      )

      assert Repo.get!(Item, item.id).pages_done == 2

      Repo.delete_all(from(p in Page, where: p.item_id == ^item.id and p.status == "done"))
      assert %{pages_done: 0, ocr_state: "waiting", progress_bp: 0} = Repo.get!(Item, item.id)
    end

    test "derived columns: sort title and languages" do
      a = item!(label: "The Voyage", language: "English; French")
      b = item!(label: "[Letters of a traveller]")
      c = item!(label: nil, pages: 0)

      assert Repo.get!(Item, a.id).sort_title == "voyage"
      assert a.languages == ["English", "French"]
      assert Repo.get!(Item, b.id).sort_title == "letters of a traveller]"
      assert b.languages == nil
      assert %{sort_title: "", ocr_state: "waiting", progress_bp: 0} = Repo.get!(Item, c.id)
    end
  end

  describe "list/1 pagination" do
    test "no cursors when everything fits on one page" do
      many!(3)
      page = Browse.list(f())
      assert ids(page) == ["it-003", "it-002", "it-001"]
      assert page.prev == nil and page.next == nil
    end

    test "exactly one full page has no next page" do
      many!(Browse.per_page())
      page = Browse.list(f())
      assert length(page.entries) == Browse.per_page()
      assert page.next == nil
    end

    test "one more than a page spills onto a second page, and back" do
      many!(Browse.per_page() + 1)
      p1 = Browse.list(f())
      assert length(p1.entries) == Browse.per_page()
      assert p1.prev == nil
      assert p1.next

      p2 = Browse.list(f(%{after: p1.next}))
      assert ids(p2) == ["it-001"]
      assert p2.prev
      assert p2.next == nil

      back = Browse.list(f(%{before: p2.prev}))
      assert ids(back) == ids(p1)
      assert back.prev == nil
      assert back.next == p1.next
    end

    test "walking forward visits every item once, in order, for every sort" do
      many!(2 * Browse.per_page() + 5)

      for sort <- Browse.sorts() do
        all = walk(f(%{sort: sort}), [])
        assert length(all) == 2 * Browse.per_page() + 5
        assert length(Enum.uniq(all)) == length(all)
      end
    end

    test "walking back from the last page reaches the first" do
      many!(3 * Browse.per_page())
      p1 = Browse.list(f(%{sort: "title"}))
      p2 = Browse.list(f(%{sort: "title", after: p1.next}))
      p3 = Browse.list(f(%{sort: "title", after: p2.next}))
      assert p3.next == nil

      b2 = Browse.list(f(%{sort: "title", before: p3.prev}))
      assert ids(b2) == ids(p2)
      b1 = Browse.list(f(%{sort: "title", before: b2.prev}))
      assert ids(b1) == ids(p1)
      assert b1.prev == nil
    end

    test "a short page before the cursor restarts at the first page" do
      many!(Browse.per_page() + 3)
      p1 = Browse.list(f())
      p2 = Browse.list(f(%{after: p1.next}))
      # items on page 1 are deleted while the visitor is on page 2
      Repo.delete_all(from i in Item, where: i.id in ["it-027", "it-026", "it-025"])

      back = Browse.list(f(%{before: p2.prev}))
      assert back.prev == nil
      assert length(back.entries) == Browse.per_page()
      assert hd(ids(back)) == "it-024"
    end

    test "malformed or mismatched cursors are ignored; stale ones restart" do
      many!(3)
      first = ids(Browse.list(f()))
      assert ids(Browse.list(f(%{after: "%%%"}))) == first
      assert ids(Browse.list(f(%{after: Base.url_encode64("[1,2]")}))) == first

      # a "progress" cursor (integer key) used with the "recent" sort
      cursor = Base.url_encode64(Jason.encode!([5, "it-001"]), padding: false)
      assert ids(Browse.list(f(%{after: cursor}))) == first

      # past the end
      cursor = Base.url_encode64(Jason.encode!(["2000-01-01T00:00:00", "a"]), padding: false)
      assert ids(Browse.list(f(%{after: cursor}))) == first
    end

    test "is a single query whatever the depth" do
      many!(2 * Browse.per_page() + 1)
      p1 = Browse.list(f())
      {p2, queries} = QueryCounter.count(fn -> Browse.list(f(%{after: p1.next})) end)
      assert length(p2.entries) == Browse.per_page()
      assert length(queries) == 1
    end
  end

  defp walk(filters, acc) do
    page = Browse.list(filters)
    acc = acc ++ ids(page)
    if page.next, do: walk(%{filters | after: page.next}, acc), else: acc
  end

  describe "list/1 sorting" do
    setup do
      item!(id: "a", label: "The Zebra", pages: 4, done: 1, inserted_at: ~N[2026-01-03 00:00:00])
      item!(id: "b", label: "apples", pages: 2, done: 2, inserted_at: ~N[2026-01-01 00:00:00])
      item!(id: "c", label: "Mangoes", pages: 3, done: 0, inserted_at: ~N[2026-01-02 00:00:00])
      :ok
    end

    test "recent, title (ignoring case and articles), progress" do
      assert ids(Browse.list(f())) == ["a", "c", "b"]
      assert ids(Browse.list(f(%{sort: "title"}))) == ["b", "c", "a"]
      assert ids(Browse.list(f(%{sort: "progress"}))) == ["b", "a", "c"]
    end

    test "entries carry progress and the first page's thumbnail" do
      [a | _] = Browse.list(f()).entries

      assert %{
               id: "a",
               page_count: 4,
               pages_done: 1,
               ocr_state: "in_progress",
               thumb: "https://iiif.example.org/iiif/2/a-0",
               thumb_width: 1000,
               thumb_height: 1500
             } = a
    end
  end

  describe "list/1 search and filters" do
    setup do
      item!(id: "v1", label: "A Voyage to Arabia", language: "English", pages: 2, done: 2)
      item!(id: "v2", label: "Voyage autour du monde", language: "French", pages: 2, done: 1)
      item!(id: "s1", label: "Sermons on 100% faith_fully", language: "English; Latin", pages: 2)
      item!(id: "g1", label: "Hidden voyage gold", status: "gold", pages: 1)
      :ok
    end

    defp listed(overrides), do: f(overrides) |> Browse.list() |> ids() |> Enum.sort()

    test "search is case-insensitive substring, all terms must match" do
      assert listed(%{q: "VOYAGE"}) == ["v1", "v2"]
      assert listed(%{q: "voy arab"}) == ["v1"]
      assert listed(%{q: "arab voy"}) == ["v1"]
      assert listed(%{q: "nothing-like-this"}) == []
    end

    test "LIKE wildcards in the search are literal" do
      assert listed(%{q: "100%"}) == ["s1"]
      assert listed(%{q: "%"}) == ["s1"]
      # "_" would match the "i" of "faith" if it were a wildcard
      assert listed(%{q: "fa_th"}) == []
      assert listed(%{q: "faith_"}) == ["s1"]
    end

    test "status filter" do
      assert listed(%{status: "done"}) == ["v1"]
      assert listed(%{status: "in_progress"}) == ["v2"]
      assert listed(%{status: "waiting"}) == ["s1"]
    end

    test "language filter matches any of an item's languages" do
      assert listed(%{lang: "English"}) == ["s1", "v1"]
      assert listed(%{lang: "Latin"}) == ["s1"]
      assert listed(%{lang: "Klingon"}) == []
    end

    test "filters combine" do
      assert listed(%{q: "voyage", lang: "French"}) == ["v2"]
      assert listed(%{q: "voyage", status: "done"}) == ["v1"]
      assert listed(%{lang: "English", status: "waiting"}) == ["s1"]
      assert listed(%{q: "voyage", lang: "English", status: "in_progress"}) == []
    end

    test "gold holder items never appear" do
      refute "g1" in listed(%{})
      assert Browse.get_entry("g1") == nil
      assert %{id: "v1"} = Browse.get_entry("v1")
    end

    test "counts: one query, status filter ignored, search and language applied" do
      {counts, queries} = QueryCounter.count(fn -> Browse.counts(f(%{status: "done"})) end)
      assert length(queries) == 1

      assert counts == %{
               all: 3,
               done: 1,
               in_progress: 1,
               waiting: 1,
               pages: 6,
               pages_done: 3
             }

      assert %{all: 2, done: 1, in_progress: 1, waiting: 0} = Browse.counts(f(%{q: "voyage"}))
      assert %{all: 2, done: 1, waiting: 1} = Browse.counts(f(%{lang: "English"}))
    end

    test "languages facet, most common first" do
      assert Browse.languages() == [{"English", 2}, {"French", 1}, {"Latin", 1}]
    end
  end

  describe "item page windows" do
    setup do
      %{item: item!(id: "big", pages: 1500, done: 600, text: &"Body of page #{&1 + 1}")}
    end

    test "page_counts is one aggregate query" do
      {counts, queries} = QueryCounter.count(fn -> Browse.page_counts("big") end)
      assert counts == {1500, 600}
      assert length(queries) == 1
    end

    test "summaries for a window, without text" do
      rows = Browse.page_summaries("big", 700, 759)
      assert length(rows) == 60
      assert hd(rows).canvas_index == 700
      assert List.last(rows).canvas_index == 759
      assert Enum.all?(rows, &(&1.text == nil))
    end

    test "reading text only for a window" do
      rows = Browse.reading_pages("big", 595, 604)
      assert Enum.map(rows, & &1.index) == Enum.to_list(595..604)
      assert hd(rows).text == "Body of page 596"
      assert List.last(rows).text == ""

      page = Repo.get_by!(Page, item_id: "big", canvas_index: 3)
      assert %{index: 3, text: "Body of page 4"} = Browse.reading_page(page.id)
    end
  end

  describe "collection filter" do
    defp collection!(slug, item_ids) do
      c =
        Repo.insert!(%GlamScribe.Library.Collection{
          slug: slug,
          title: slug,
          filter: slug,
          source_url: "https://digital-collections.princeton.edu/collections/#{slug}"
        })

      for id <- item_ids,
          do: Repo.insert!(%GlamScribe.Library.CollectionItem{collection_id: c.id, item_id: id})

      c
    end

    test "lists and counts only the collection's items, by slug" do
      [a, b, c] = for i <- 1..3, do: item!(id: "c-#{i}", label: "Item #{i}", pages: 1)
      collection!("greek", [a.id, b.id])
      collection!("other", [c.id])

      assert Browse.parse(%{"collection" => " greek "}).collection == "greek"
      assert Browse.to_params(f(%{collection: "greek"})) == [collection: "greek"]
      assert Browse.filtered?(f(%{collection: "greek"}))

      assert f(%{collection: "greek"}) |> Browse.list() |> ids() |> Enum.sort() == ["c-1", "c-2"]
      assert f(%{collection: "nope"}) |> Browse.list() |> ids() == []
      assert %{all: 2} = Browse.counts(f(%{collection: "greek"}))

      # combines with search
      assert f(%{collection: "greek", q: "Item 2"}) |> Browse.list() |> ids() == ["c-2"]
    end
  end
end
