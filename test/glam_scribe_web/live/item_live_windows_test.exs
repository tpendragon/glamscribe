defmodule GlamScribeWeb.ItemLiveWindowsTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GlamScribe.LibraryFixtures

  alias GlamScribe.{Library, QueryCounter, Repo}
  alias GlamScribe.Library.Page

  @pages 1500

  setup do
    item!(id: "big", label: "A long register", pages: @pages, done: 600, text: &"Body #{&1 + 1}")
    :ok
  end

  # canvas indexes of the rendered entries in a stream container
  defp indexes(view, selector, attr) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(fn node -> node |> LazyHTML.attribute(attr) |> hd() end)
  end

  defp thumbs(view) do
    view
    |> indexes("#thumbs > a", "href")
    |> Enum.map(fn href ->
      %{"page" => n} = href |> URI.parse() |> Map.get(:query) |> URI.decode_query()
      String.to_integer(n) - 1
    end)
  end

  defp ft_sections(view),
    do: view |> indexes("#full-text > section", "data-page") |> Enum.map(&String.to_integer/1)

  describe "thumbnail strip" do
    test "only a window of thumbnails is loaded, around the current page", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big")
      assert thumbs(view) == Enum.to_list(0..49)
      refute has_element?(view, "#thumbs-load-before")
      assert has_element?(view, "#thumbs-load-after")
      assert has_element?(view, "#thumbs[phx-viewport-bottom='thumbs-after']")
      refute has_element?(view, "#thumbs[phx-viewport-top]")

      {:ok, view, _} = live(conn, ~p"/items/big?page=1200")
      assert thumbs(view) == Enum.to_list(1179..1228)
      assert has_element?(view, "#thumbs a[data-current='true'][aria-current='page']", "1200")
      assert has_element?(view, "#thumbs-load-before")

      {:ok, view, _} = live(conn, ~p"/items/big?page=#{@pages}")
      assert thumbs(view) == Enum.to_list((@pages - 50)..(@pages - 1))
      refute has_element?(view, "#thumbs-load-after")
      refute has_element?(view, "#thumbs[phx-viewport-bottom]")
    end

    test "thumbnails carry width/height so they don't shift the layout", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big")
      assert has_element?(view, "#thumbs img[width='100'][height='150'][loading='lazy']")
    end

    test "scrolling toward either end loads chunks, capped by the stream limit", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big?page=700")
      assert thumbs(view) == Enum.to_list(679..728)

      render_hook(view, "thumbs-after", %{})
      assert thumbs(view) == Enum.to_list(679..758)

      render_hook(view, "thumbs-after", %{})
      # 90 at most: the far end is pruned
      assert thumbs(view) == Enum.to_list(699..788)

      render_hook(view, "thumbs-before", %{})
      assert thumbs(view) == Enum.to_list(669..758)

      view |> element("#thumbs-load-before") |> render_click()
      assert thumbs(view) == Enum.to_list(639..728)

      # flung past the top: start over from page 1
      render_hook(view, "thumbs-before", %{"_overran" => true})
      assert thumbs(view) == Enum.to_list(0..49)
    end

    test "moving within the window keeps it; jumping outside re-centres it", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big?page=10")
      render_hook(view, "nav", %{"dir" => 1})
      assert_patch(view, ~p"/items/big?page=11")
      assert thumbs(view) == Enum.to_list(0..49)
      assert has_element?(view, "#thumbs a[data-current='true']", "11 ·")
      assert length(indexes(view, "#thumbs a[data-current='true']", "href")) == 1

      view |> form("#page-jump", jump: %{page: "900"}) |> render_submit()
      assert_patch(view, ~p"/items/big?page=900")
      assert thumbs(view) == Enum.to_list(879..928)
      assert has_element?(view, "#page-jump-input[value='900']")
    end

    test "jump clamps to the item's pages", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big")
      view |> form("#page-jump", jump: %{page: "99999"}) |> render_submit()
      assert_patch(view, ~p"/items/big?page=#{@pages}")

      view |> form("#page-jump", jump: %{page: "abc"}) |> render_submit()
      assert has_element?(view, "#page-jump-input[value='#{@pages}']")
    end

    test "live updates touch only loaded thumbnails", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big")
      far = Repo.get_by!(Page, item_id: "big", canvas_index: 1400)
      near = Repo.get_by!(Page, item_id: "big", canvas_index: 1)

      Repo.update!(Page.changeset(far, %{status: "error"}))
      Library.broadcast("big", {:page_updated, "big", far.id})
      refute has_element?(view, "#thumb-#{far.id}")

      Repo.update!(Page.changeset(near, %{status: "error"}))
      Library.broadcast("big", {:page_updated, "big", near.id})
      assert has_element?(view, ~s(#thumb-#{near.id} span[title="Couldn't read"]))
      assert thumbs(view) == Enum.to_list(0..49)
    end
  end

  describe "full text" do
    test "loads text for a window of pages only, and more on scroll", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big?page=300")
      view |> element("#toggle-full-text") |> render_click()
      assert ft_sections(view) == Enum.to_list(296..310)
      assert has_element?(view, "#ft-page-299", "Body 300")
      assert has_element?(view, "#ft-load-before")
      assert has_element?(view, "#ft-load-after")

      render_hook(view, "ft-after", %{})
      assert ft_sections(view) == Enum.to_list(296..320)
      render_hook(view, "ft-after", %{})
      render_hook(view, "ft-after", %{})
      # capped at 40
      assert ft_sections(view) == Enum.to_list(301..340)

      view |> element("#ft-load-before") |> render_click()
      assert ft_sections(view) == Enum.to_list(291..330)

      # scroll-spy moves the current page without re-windowing
      render_hook(view, "spy_page", %{"index" => 310})
      assert_patch(view, ~p"/items/big?page=311")
      assert ft_sections(view) == Enum.to_list(291..330)
      assert has_element?(view, "#ft-page-310.border-stone-800")

      # navigating far away re-centres the text too
      render_hook(view, "jump", %{"jump" => %{"page" => "1000"}})
      assert_patch(view, ~p"/items/big?page=1000")
      assert ft_sections(view) == Enum.to_list(996..1010)

      view |> element("#toggle-full-text") |> render_click()
      refute has_element?(view, "#full-text")
    end

    test "a finished page updates in the full text", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/big?page=700")
      view |> element("#toggle-full-text") |> render_click()
      page = Repo.get_by!(Page, item_id: "big", canvas_index: 700)
      Repo.update!(Page.changeset(page, %{status: "done", text: "Freshly read"}))
      Library.broadcast("big", {:page_updated, "big", page.id})
      assert has_element?(view, "#ft-page-700", "Freshly read")
      # progress follows
      assert render(view) =~ "601 of 1,500"
    end
  end

  describe "query count" do
    test "opening a page is a handful of queries regardless of page count", %{conn: conn} do
      {{:ok, view, _}, queries} =
        QueryCounter.count(fn -> live(conn, ~p"/items/big?page=750") end)

      # item, page counts, thumbnail window, current page — dead + connected
      assert length(queries) == 8

      {_, queries} = QueryCounter.count(fn -> render_hook(view, "nav", %{"dir" => 1}) end)
      # current page + re-rendering the old and new current thumbnails
      assert length(queries) == 3

      {_, queries} = QueryCounter.count(fn -> render_hook(view, "thumbs-after", %{}) end)
      assert length(queries) == 1
    end
  end
end
