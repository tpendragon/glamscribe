defmodule GlamScribe.SearchTest do
  use GlamScribe.DataCase, async: true

  import GlamScribe.DatasetFixtures

  alias GlamScribe.{QueryCounter, Repo, Search}
  alias GlamScribe.Library.Page
  alias GlamScribe.Search.{Query, Segment}

  doctest Search

  setup do
    %{item: insert_item(%{id: "book-#{System.unique_integer([:positive])}", page_count: 0})}
  end

  # a finished page read whole (one block of text), or by regions
  defp page(item, n, text, regions \\ []) do
    Repo.insert!(%Page{
      item_id: item.id,
      canvas_index: n,
      canvas_id: "https://library.example.edu/iiif/book/canvas/#{n}",
      width: 1000,
      height: 1500,
      status: "done",
      text: text,
      regions: regions
    })
  end

  defp region(text, bbox, label \\ "text"),
    do: %{"bbox" => bbox, "label" => label, "text" => text}

  defp find(item, q, page \\ 0) do
    Search.ensure_indexed(item)
    Search.search(item, Query.parse(q), page)
  end

  defp matches(result), do: Enum.map(result.hits, & &1.match)

  describe "indexing" do
    test "each annotation's text is a segment; furniture and empty pages aren't searched", %{
      item: item
    } do
      page(item, 0, "", [
        region("Chapter One", [100, 100, 900, 300]),
        region("12", [480, 1400, 520, 1450], "page_number"),
        region(nil, [100, 400, 900, 900], "figure")
      ])

      page(item, 1, "The whole page, read as one block.")
      page(item, 2, "")
      Search.ensure_indexed(item)

      segs =
        Repo.all(
          from s in Segment, where: s.item_id == ^item.id, order_by: [s.canvas_index, s.ord]
        )

      assert [
               %{
                 canvas_index: 0,
                 anno_key: "r0",
                 text: "Chapter One",
                 x: 100,
                 y: 100,
                 w: 800,
                 h: 200
               },
               %{canvas_index: 1, anno_key: "page", x: 0, y: 0, w: 1000, h: 1500},
               %{canvas_index: 2, anno_key: "", text: ""}
             ] = segs

      assert find(item, "12").total == 0
    end

    test "nothing is redone when nothing changed; a re-read page is", %{item: item} do
      p = page(item, 0, "first reading")
      Search.ensure_indexed(item)

      {_, queries} = QueryCounter.count(fn -> Search.ensure_indexed(item) end)
      assert length(queries) == 2

      p
      |> Ecto.Changeset.change(
        text: "second reading",
        updated_at: NaiveDateTime.add(p.updated_at, 5)
      )
      |> Repo.update!()

      assert find(item, "second").total == 1
      assert find(item, "first").total == 0
    end

    test "a page no longer finished leaves the index", %{item: item} do
      p = page(item, 0, "vanishing words")
      assert find(item, "vanishing").total == 1

      Repo.update!(Ecto.Changeset.change(p, status: "pending"))
      assert find(item, "vanishing").total == 0
      assert Repo.aggregate(from(s in Segment, where: s.item_id == ^item.id), :count) == 0
    end

    test "segments from an older index format are redone", %{item: item} do
      page(item, 0, "words")
      Search.ensure_indexed(item)

      Repo.update_all(from(s in Segment, where: s.item_id == ^item.id),
        set: [rev: 0, folded: "stale"]
      )

      assert find(item, "words").total == 1
      assert [%{rev: rev}] = Repo.all(from s in Segment, where: s.item_id == ^item.id)
      assert rev == Search.rev()
    end
  end

  describe "matching" do
    test "a word matches at word starts, in reading order, in its original spelling", %{
      item: item
    } do
      page(item, 1, "Cats and a scatter of cats.")

      page(item, 0, "", [
        region("The CAT sat.", [0, 0, 500, 100]),
        region("catalogue", [0, 200, 500, 300])
      ])

      result = find(item, "cat")
      assert matches(result) == ["CAT", "cat", "Cat", "cat"]
      assert Enum.map(result.hits, & &1.canvas_index) == [0, 0, 1, 1]
      assert hd(result.hits).box == {0, 0, 500, 100}
      assert Enum.at(result.hits, 2).box == {0, 0, 1000, 1500}
    end

    test "a quoted term matches only whole, and phrases across punctuation and lines", %{
      item: item
    } do
      page(item, 0, "Cats, the cat; New\nYork and new-york.")

      assert matches(find(item, ~s("cat"))) == ["cat"]

      assert matches(find(item, ~s("new york"))) ==
               ["New\nYork", "new-york"] |> Enum.map(&String.replace(&1, "\n", " "))
    end

    test "every term must be somewhere in the item, not on the same page", %{item: item} do
      page(item, 0, "Moscow in winter")
      page(item, 1, "Paris in spring")

      assert find(item, "moscow paris").total == 2
      assert find(item, "moscow london").total == 0
    end

    test "accents, old spellings and character variants match", %{item: item} do
      page(item, 0, "Ἡ Καθημερινή. Въ Москвѣ хлѣбъ. IVLIVS. 學校と廣島")

      assert matches(find(item, "καθημερινη")) == ["Καθημερινή"]
      assert matches(find(item, "москве")) == ["Москвѣ"]
      assert matches(find(item, ~s("хлеб"))) == ["хлѣбъ"]
      assert matches(find(item, "julius")) == ["IVLIVS"]
      assert matches(find(item, "学校")) == ["學校"]
      assert matches(find(item, "広島")) == ["廣島"]
    end

    test "Chinese and Japanese match inside a run; Arabic after a particle", %{item: item} do
      page(item, 0, "東京都の大学 والكتاب")

      assert matches(find(item, "大学")) == ["大学"]
      assert matches(find(item, "كتاب")) == ["كتاب"]
    end

    test "the words around a match, cut at word edges", %{item: item} do
      before = Enum.map_join(1..30, " ", &"w#{&1}")
      page(item, 0, before <> " target  word\n here")

      [hit] = find(item, "target").hits
      assert hit.match == "target"
      assert hit.after == " word here"
      assert String.ends_with?(hit.before, "w30 ")
      refute String.starts_with?(hit.before, "w1 ")
      assert String.length(hit.before) <= 51
    end

    test "a quoted term at the very end of its text", %{item: item} do
      page(item, 0, "the end")
      assert matches(find(item, ~s("end"))) == ["end"]
    end

    test "unspaced text is cut at the context length, not at a word", %{item: item} do
      run = String.duplicate("東京", 40)
      page(item, 0, run <> "大学" <> run)

      [hit] = find(item, "大学").hits
      assert String.length(hit.before) == 50
      assert String.length(hit.after) == 50
    end

    test "context cut inside a character keeps whole characters", %{item: item} do
      # 3-byte characters: an 800-byte window starts mid-character
      run = String.duplicate("東", 400)
      page(item, 0, "a" <> run <> "大学" <> run <> "a")

      [hit] = find(item, "大学").hits
      assert String.valid?(hit.before) and String.valid?(hit.after)
      assert hit.before == String.duplicate("東", 50)
    end

    test "a page with no size has no box", %{item: item} do
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 0,
        canvas_id: "https://library.example.edu/iiif/book/canvas/0",
        status: "done",
        text: "sizeless",
        regions: []
      })

      assert [%{box: nil}] = find(item, "sizeless").hits
    end

    test "overlapping terms give one hit per place", %{item: item} do
      page(item, 0, "newspaper news")
      assert matches(find(item, "news newspaper")) == ["newspaper", "news"]
    end

    test "hits are paged and capped", %{item: item} do
      page(item, 0, String.duplicate("word ", 1100))

      first = find(item, "word")
      assert first.total == 1000
      assert length(first.hits) == Search.page_size()
      assert length(find(item, "word", 4).hits) == 200
      assert find(item, "word", 5).hits == []
    end

    test "no terms, no search", %{item: item} do
      page(item, 0, "words")
      assert Search.search(item, [], 0) == %{total: 0, hits: []}
    end

    test "a common term reads the item a batch at a time and stops at the cap", %{item: item} do
      # 600 segments (3 batches), two hits each: the first 1000 are kept
      for n <- 0..599, do: page(item, n, "the word and the other word")

      assert find(item, "the").total == 1000
      assert List.last(find(item, "the", 4).hits).canvas_index == 499
    end

    test "a term past the cap is still looked for, so every term must be there", %{
      item: item
    } do
      page(item, 0, String.duplicate("word ", 1100))
      page(item, 1, "rare")
      page(item, 2, "rarely")

      assert find(item, "word rare").total == 1000
      assert find(item, ~s(word "rar")).total == 0
    end

    test "a search that runs too long answers :timeout", %{item: item} do
      p = page(item, 0, "x")
      Search.ensure_indexed(item)
      filler = String.duplicate("filler text ", 1000)

      Repo.insert_all(
        Segment,
        for ord <- 1..3000 do
          %{
            item_id: item.id,
            page_id: p.id,
            canvas_index: 0,
            canvas_id: p.canvas_id,
            ord: ord,
            anno_key: "r#{ord}",
            text: filler,
            folded: filler,
            page_updated_at: p.updated_at,
            rev: Search.rev()
          }
        end
      )

      Application.put_env(:glam_scribe, :search_statement_timeout_ms, 1)
      on_exit(fn -> Application.delete_env(:glam_scribe, :search_statement_timeout_ms) end)

      assert Search.search(item, Query.parse("absentword"), 0) == :timeout
    end

    test "only the item's own segments are searched" do
      a = insert_item(%{id: "a-#{System.unique_integer([:positive])}"})
      b = insert_item(%{id: "b-#{System.unique_integer([:positive])}"})
      page(a, 0, "shared word")
      page(b, 0, "shared word")

      assert find(a, "shared").total == 1
    end
  end
end
