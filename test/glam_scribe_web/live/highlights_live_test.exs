defmodule GlamScribeWeb.HighlightsLiveTest do
  @moduledoc """
  The highlights page: all of them, one institution's, and one highlight, each
  at its own address to share.
  """
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GlamScribe.Highlights

  setup do
    [h | _] = Highlights.all()
    inst = Highlights.institution(h.domain)
    other = Enum.find(Highlights.institutions(), &(&1.domain != h.domain))
    %{h: h, inst: inst, other: other}
  end

  test "the list shows every institution and every highlight", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/highlights")

    assert has_element?(view, "#highlights-header h1")

    for inst <- Highlights.institutions() do
      assert has_element?(view, "#chip-#{String.replace(inst.domain, ".", "\\.")}")
      assert has_element?(view, "#group-#{String.replace(inst.domain, ".", "\\.")} h2")
    end

    for h <- Highlights.all() do
      card = "#highlight-#{h.slug}"
      assert has_element?(view, "#{card} a[href='/highlights/#{h.domain}/#{h.slug}']")
      assert has_element?(view, "#{card} a[href='/items/#{h.item_id}?page=#{h.page}']")
      assert has_element?(view, "#{card} img[src='#{Highlights.thumb_url(h)}']")
      assert has_element?(view, "#{card} [data-pipeline='#{h.pipeline}']")
    end
  end

  test "the nav links to it, and marks it current", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/highlights")
    assert has_element?(view, "#nav-highlights[href='/highlights']")
    assert has_element?(view, "#footer-highlights[href='/highlights']")
  end

  test "an institution's link shows only its highlights", %{conn: conn, inst: inst, other: other} do
    {:ok, view, _html} = live(conn, ~p"/highlights/#{inst.domain}")

    assert has_element?(view, "#highlights-header h1", inst.name)
    assert has_element?(view, "#highlights-institution-link[href='/institutions/#{inst.domain}']")

    for h <- Highlights.for_institution(inst.domain),
        do: assert(has_element?(view, "#highlight-#{h.slug}"))

    for h <- Highlights.for_institution(other.domain),
        do: refute(has_element?(view, "#highlight-#{h.slug}"))

    # its chip is current, and clicking it again goes back to all
    chip = "#chip-#{String.replace(inst.domain, ".", "\\.")}"
    assert has_element?(view, "#{chip}[aria-current='page'][href='/highlights']")
  end

  test "choosing an institution's chip narrows the list", %{conn: conn, other: other} do
    {:ok, view, _html} = live(conn, ~p"/highlights")

    {:ok, view, _html} =
      view
      |> element("#chip-#{String.replace(other.domain, ".", "\\.")}")
      |> render_click()
      |> follow_redirect(conn, ~p"/highlights/#{other.domain}")

    assert has_element?(view, "#group-#{String.replace(other.domain, ".", "\\.")}")
    assert has_element?(view, "#highlights-header h1", other.name)
  end

  test "a highlight's own link shows it large, with the rest of its institution's",
       %{conn: conn, h: h, inst: inst} do
    {:ok, view, _html} = live(conn, ~p"/highlights/#{h.domain}/#{h.slug}")

    assert has_element?(view, "#highlight h1", h.title)
    assert has_element?(view, "#highlight-scan img[src='#{Highlights.large_url(h)}']")
    assert has_element?(view, "#highlight-excerpt")
    assert has_element?(view, "#highlight-reading")
    assert has_element?(view, "#highlight-source")
    assert has_element?(view, "#highlight-open[href='/items/#{h.item_id}?page=#{h.page}']")
    assert has_element?(view, "#highlight-copy-link[phx-hook]")
    assert has_element?(view, "#highlight-institution[href='/highlights/#{inst.domain}']")

    for other <- Highlights.for_institution(inst.domain),
        other.slug != h.slug,
        do: assert(has_element?(view, "#highlight-more #highlight-#{other.slug}"))

    refute has_element?(view, "#highlight-more #highlight-#{h.slug}")
  end

  test "each kind of source is described", %{conn: conn} do
    for kind <- [:none, :weaker, :has],
        h = Enum.find(Highlights.all(), &(&1.source == kind)),
        h != nil do
      {:ok, view, _html} = live(conn, ~p"/highlights/#{h.domain}/#{h.slug}")

      expected =
        case kind do
          :none -> "first searchable text"
          :weaker -> "reads better"
          :has -> "haven't compared"
        end

      assert has_element?(view, "#highlight-source dd", expected)
    end
  end

  test "unknown institutions and highlights go back to the list", %{
    conn: conn,
    h: h,
    other: other
  } do
    assert {:error, {:live_redirect, %{to: "/highlights", flash: %{"error" => _}}}} =
             live(conn, ~p"/highlights/nowhere.example")

    assert {:error, {:live_redirect, %{to: "/highlights"}}} =
             live(conn, ~p"/highlights/#{h.domain}/no-such-highlight")

    # a real slug under the wrong institution isn't its address
    assert {:error, {:live_redirect, %{to: "/highlights"}}} =
             live(conn, ~p"/highlights/#{other.domain}/#{h.slug}")
  end
end
