defmodule GlamScribeWeb.ItemLiveStruckTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GlamScribe.LibraryFixtures

  alias GlamScribe.Repo
  alias GlamScribe.Library.Page

  defp set_page(item, n, changes) do
    Repo.get_by!(Page, item_id: item.id, canvas_index: n)
    |> Ecto.Changeset.change(changes)
    |> Repo.update!()
  end

  test "struck-through text (~~…~~) is drawn struck through, without the marks", %{conn: conn} do
    item = item!(pages: 2, done: 2)

    set_page(item, 0,
      text: "Hotel ~~Malherbe~~\n\nWhite Peacock",
      regions: [
        %{"bbox" => [100, 100, 900, 200], "label" => "text", "text" => "Hotel ~~Malherbe~~"},
        %{"bbox" => [100, 300, 900, 400], "label" => "text", "text" => "White Peacock"}
      ]
    )

    set_page(item, 1, text: "Read whole: ~~cancelled~~ entry", regions: [])

    {:ok, view, _} = live(conn, ~p"/items/#{item.id}")
    assert has_element?(view, "#block-0 del", "Malherbe")
    refute view |> element("#block-0") |> render() =~ "~~"
    refute has_element?(view, "#block-1 del")

    # a page read whole, and the full-text reader
    render_patch(view, ~p"/items/#{item.id}?page=2")
    assert has_element?(view, "#text-panel del", "cancelled")

    view |> element("#toggle-full-text") |> render_click()
    assert has_element?(view, "#full-text del", "Malherbe")
    assert has_element?(view, "#full-text del", "cancelled")
  end

  test "a search match inside struck text is marked and struck", %{conn: conn} do
    item = item!(pages: 1, done: 1, text: fn _ -> "Hotel ~~Malherbe~~ here" end)
    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=malherbe")
    render_async(view, 5_000)
    view |> element("#toggle-results") |> render_click()
    assert has_element?(view, "#text-panel del mark", "Malherbe")
  end

  test "the text is shown exactly as stored: no added breaks or spaces, markup escaped", %{
    conn: conn
  } do
    item = item!(pages: 1, done: 1)
    text = "Hotel ~~Malherbe~~ here,\n  then <b>more</b> & more"
    set_page(item, 0, text: text, regions: [])

    {:ok, view, _} = live(conn, ~p"/items/#{item.id}?q=more")
    render_async(view, 5_000)
    # the results list gives way to the page's text
    view |> element("#toggle-results") |> render_click()

    shown = fn sel ->
      html = view |> element(sel) |> render()
      refute html =~ "<b>"
      html |> LazyHTML.from_fragment() |> LazyHTML.text()
    end

    expected = "Hotel Malherbe here,\n  then <b>more</b> & more"
    assert shown.("#text-panel .ocr-text") == expected
    assert has_element?(view, "#text-panel .ocr-text mark", "more")
    assert has_element?(view, "#text-panel .ocr-text del", "Malherbe")

    view |> element("#toggle-full-text") |> render_click()
    assert shown.("#full-text pre") == expected
  end
end
