defmodule GlamScribeWeb.ItemLiveSearchTest do
  # search slots and rate limits are global
  use GlamScribeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import GlamScribe.LibraryFixtures

  alias GlamScribe.{RateLimiter, Repo}
  alias GlamScribe.Library.Page

  setup do
    item =
      item!(
        pages: 3,
        done: 3,
        text: fn
          0 -> "Nothing here."
          1 -> "Въ Москвѣ зимой."
          2 -> ""
        end
      )

    # page 3 read by regions: the match is in the second
    Repo.get_by!(Page, item_id: item.id, canvas_index: 2)
    |> Ecto.Changeset.change(
      text: "Chapter One\nMoscow again",
      regions: [
        %{"bbox" => [100, 100, 900, 200], "label" => "title", "text" => "Chapter One"},
        %{"bbox" => [100, 300, 900, 600], "label" => "text", "text" => "Moscow again"}
      ]
    )
    |> Repo.update!()

    %{item: item}
  end

  defp search(view, q) do
    view |> form("#item-search", search: %{q: q}) |> render_submit()
    render_async(view, 5_000)
  end

  test "results list each match with its page; old spellings match", %{conn: conn, item: item} do
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}")
    assert has_element?(view, "#item-search")

    search(view, "москве")
    assert_patch(view, ~p"/items/#{item.id}?#{[page: 1, q: "москве"]}")
    assert has_element?(view, "#search-summary", "1 match")
    assert has_element?(view, "#search-hits li", "p.\u00a02")
    assert has_element?(view, "#search-hits mark", "Москвѣ")
  end

  test "picking a match goes to its page, marks its box and its region", %{
    conn: conn,
    item: item
  } do
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=moscow")
    render_async(view, 5_000)
    assert has_element?(view, "#search-summary", "1 match")

    view |> element("#search-hits a") |> render_click()
    assert_patch(view, ~p"/items/#{item.id}?#{[page: 3, q: "moscow", hit: 0]}")

    assert has_element?(view, "#page-image rect.search-hit[data-selected]")
    assert has_element?(view, "#item-viewer[data-hit='0']")

    # back to the page's text: the region holding it is marked, the word too
    view |> element("#toggle-results") |> render_click()
    assert has_element?(view, "#block-1[data-hit='selected'] mark", "Moscow")
    refute has_element?(view, "#block-0[data-hit]")
  end

  test "a page read whole marks its words, not a box", %{conn: conn, item: item} do
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?#{[page: 2, q: "москве", hit: 0]}")
    render_async(view, 5_000)
    view |> element("#toggle-results") |> render_click()

    refute has_element?(view, "#page-image rect.search-hit")
    assert has_element?(view, "#text-panel mark", "Москвѣ")
  end

  test "navigating keeps the search; clearing ends it", %{conn: conn, item: item} do
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=moscow")
    render_async(view, 5_000)

    render_patch(view, ~p"/items/#{item.id}?page=2")
    assert has_element?(view, "#search-summary")

    view |> element("#clear-search") |> render_click()
    assert_patch(view, ~p"/items/#{item.id}?page=2")
    refute has_element?(view, "#search-summary")
    refute has_element?(view, "#search-results")

    # an empty search clears it too
    search(view, "moscow")
    assert has_element?(view, "#search-summary")
    view |> form("#item-search", search: %{q: "  "}) |> render_submit()
    refute has_element?(view, "#search-summary")
  end

  test "nothing found, or nothing searchable", %{conn: conn, item: item} do
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}")
    search(view, "zzzzzz")
    assert has_element?(view, "#search-none")
    assert has_element?(view, "#search-summary", "0 matches")

    # a one-letter query has no terms: no search runs
    search(view, "a")
    assert has_element?(view, "#search-none")
  end

  test "more matches load a page at a time", %{conn: conn, item: item} do
    Repo.get_by!(Page, item_id: item.id, canvas_index: 0)
    |> Ecto.Changeset.change(text: String.duplicate("word ", 250))
    |> Repo.update!()

    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=word")
    render_async(view, 5_000)
    assert has_element?(view, "#search-summary", "250 matches")
    assert has_element?(view, "#hit-199")
    refute has_element?(view, "#hit-200")

    view |> element("#more-hits") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#hit-249")
    refute has_element?(view, "#more-hits")

    # nothing more to load
    render_click(view, "more_hits", %{})
    assert has_element?(view, "#hit-249")
  end

  test "busy: say so, and try again", %{conn: conn, item: item} do
    Application.put_env(:glam_scribe, :search_slots, 0)
    on_exit(fn -> Application.delete_env(:glam_scribe, :search_slots) end)

    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=moscow")
    render_async(view, 5_000)
    assert has_element?(view, "#search-busy")

    Application.put_env(:glam_scribe, :search_slots, 4)
    view |> element("#search-retry") |> render_click()
    render_async(view, 5_000)
    refute has_element?(view, "#search-busy")
    assert has_element?(view, "#search-summary", "1 match")
  end

  test "too many searches from one address", %{conn: conn, item: item} do
    config = Application.get_env(:glam_scribe, GlamScribeWeb.Plugs.RateLimit, [])

    Application.put_env(
      :glam_scribe,
      GlamScribeWeb.Plugs.RateLimit,
      Keyword.put(config, :search_per_ip_per_minute, 0)
    )

    on_exit(fn ->
      Application.put_env(:glam_scribe, GlamScribeWeb.Plugs.RateLimit, config)
      RateLimiter.reset()
    end)

    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=moscow")
    assert has_element?(view, "#search-busy", "wait a minute")
    assert has_element?(view, "#search-summary", "moscow")
  end

  test "several matches in one region, none picked: the region is marked once", %{
    conn: conn,
    item: item
  } do
    page = Repo.get_by!(Page, item_id: item.id, canvas_index: 2)

    page
    |> Ecto.Changeset.change(
      regions: [
        %{"bbox" => [100, 300, 900, 600], "label" => "text", "text" => "Moscow, Moscow"}
      ],
      updated_at: NaiveDateTime.add(page.updated_at, 5)
    )
    |> Repo.update!()

    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?#{[page: 3, q: "moscow"]}")
    render_async(view, 5_000)
    view |> element("#toggle-results") |> render_click()
    assert has_element?(view, "#block-0[data-hit='hit']")
    refute has_element?(view, "#page-image rect.search-hit[data-selected]")
  end

  test "an empty q in the address ends the search; stray events do nothing", %{
    conn: conn,
    item: item
  } do
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}")
    render_click(view, "more_hits", %{})
    refute has_element?(view, "#search-summary")

    search(view, "moscow")
    render_patch(view, ~p"/items/#{item.id}?q=")
    refute has_element?(view, "#search-summary")
  end

  test "a search on an item without pages", %{conn: conn} do
    item = item!(pages: 0)
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=moscow")
    render_async(view, 5_000)
    assert has_element?(view, "#search-summary", "0 matches")
  end

  test "an item with nothing read has no search box", %{conn: conn} do
    item = item!(pages: 2, done: 0)
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}")
    refute has_element?(view, "#item-search")
  end
end
