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
    render_async(view)
    view |> element("#toggle-results") |> render_click()
    assert has_element?(view, "#text-panel del mark", "Malherbe")
  end
end
