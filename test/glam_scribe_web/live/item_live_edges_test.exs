defmodule GlamScribeWeb.ItemLiveEdgesTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GlamScribe.LibraryFixtures
  import Ecto.Query

  alias GlamScribe.Repo
  alias GlamScribe.Library.Page

  defp page(item_id, i), do: Repo.get_by!(Page, item_id: item_id, canvas_index: i)

  test "an item without pages shows an empty viewer", %{conn: conn} do
    item!(id: "empty", pages: 0)
    {:ok, view, _} = live(conn, ~p"/items/empty")
    assert has_element?(view, "#item-viewer")
    refute has_element?(view, "#thumbs > a")
    refute has_element?(view, "#thumbs-load-after")

    # a page that turns up later (window not loaded yet) is counted, not streamed
    Repo.insert!(%Page{item_id: "empty", canvas_index: 0, status: "done", text: "late"})
    render_click(view, "toggle_mode", %{})
    send(view.pid, {:page_updated, "empty", page("empty", 0).id})
    refute has_element?(view, "#thumbs > a")
  end

  test "small items: the window already holds every page", %{conn: conn} do
    item!(id: "small", pages: 3)
    {:ok, view, _} = live(conn, ~p"/items/small")
    render_hook(view, "thumbs-after", %{})
    render_hook(view, "thumbs-before", %{})
    assert has_element?(view, "#thumbs > a", "3")

    # a bad ?page stays on the current page
    render_patch(view, ~p"/items/small?page=abc")
    assert has_element?(view, "#thumbs a[data-current='true']", "1 ·")
  end

  test "a page that vanished from the window is skipped when the highlight moves", %{conn: conn} do
    item!(id: "gone", pages: 3)
    {:ok, view, _} = live(conn, ~p"/items/gone")
    Repo.delete!(page("gone", 0))
    render_patch(view, ~p"/items/gone?page=2")
    assert has_element?(view, "#thumbs a[data-current='true']", "2 ·")
  end

  test "error pages, flags, in-progress dots and unknown sizes", %{conn: conn} do
    item!(id: "odd", pages: 2)

    Repo.update!(
      Page.changeset(page("odd", 0), %{
        status: "error",
        error: "model exploded",
        stats: %{"flagged" => 2}
      })
    )

    Repo.update_all(from(p in Page, where: p.item_id == "odd" and p.canvas_index == 1),
      set: [status: "processing", width: nil, height: nil]
    )

    # readers get a plain message; admins the error itself and the flag count
    {:ok, view, _} = live(conn, ~p"/items/odd")
    assert has_element?(view, "#page-error", "We couldn't read this page")
    refute has_element?(view, "#page-error-detail")
    refute has_element?(view, "#item-viewer", "2 flagged")

    {:ok, view, _} = live(log_in_admin(conn), ~p"/items/odd")
    assert has_element?(view, "#page-error-detail", "model exploded")
    assert has_element?(view, "#item-viewer", "2 flagged")
    assert has_element?(view, "#thumb-#{page("odd", 1).id} span.bg-sky-500")
    render_patch(view, ~p"/items/odd?page=2")
    assert has_element?(view, "#text-panel", "No text yet: being read now")
    assert has_element?(view, "#thumb-#{page("odd", 1).id} img[width='100'][height='150']")
  end
end
