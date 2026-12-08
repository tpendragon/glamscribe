defmodule GlamScribeWeb.HomeAndInstitutionsLiveTest do
  @moduledoc """
  The home page's plain-language introduction, and institutions on the
  public pages: the library's label and filter, the item page's label.
  """
  use GlamScribeWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Institutions, Repo}
  alias GlamScribe.Library.Item

  defp owned_by(%Item{} = item, inst) do
    Repo.update_all(from(i in Item, where: i.id == ^item.id), set: [institution_id: inst.id])
    item
  end

  describe "home page" do
    test "explains the project, how to help and how to get the text", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/")

      assert has_element?(view, "#intro h1#intro-heading")
      assert has_element?(view, "#intro-help h2")
      assert has_element?(view, "#intro-contribute-link[href='/contribute']")
      assert has_element?(view, "#intro-request-link[href='/request']")
      assert has_element?(view, "#intro-data-link[href='/data']")
      assert has_element?(view, "#intro-technical summary")
      # the library follows under its own heading
      assert has_element?(view, "h2#library-heading")

      # one h1, and the technical terms only in the librarians' section
      doc = LazyHTML.from_document(html)
      assert doc |> LazyHTML.query("h1") |> Enum.count() == 1
      plain = doc |> LazyHTML.query("#intro-ways") |> LazyHTML.text()
      refute plain =~ ~r/IIIF|manifest|WebGPU|pipeline/i
      assert plain =~ "text"
      # the product is named in the introduction
      assert has_element?(view, "#intro", "GlamScribe reads those pictures")
    end

    test "every page's footer links what the top bar doesn't", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/institutions")
      assert has_element?(view, "#page-shell > #site-footer")

      for {id, href} <- [
            {"request", "/request"},
            {"institutions", "/institutions"},
            {"data", "/data"},
            {"evals", "/evals"},
            {"models", "/models"}
          ] do
        assert has_element?(view, "#footer-#{id}[href='#{href}']")
      end

      # not under the item page's full-height viewer
      item = item!(id: "footless", pages: 1)
      {:ok, view, _} = live(conn, ~p"/items/#{item.id}")
      refute has_element?(view, "#site-footer")
    end
  end

  describe "library" do
    setup do
      yale = Institutions.ensure_approved("yale.edu", "admin")
      {:ok, yale} = Institutions.rename(yale, "Yale University")
      princeton = Institutions.get_by_domain("princeton.edu")
      y = item!(id: "inst-y", label: "From Yale", pages: 1) |> owned_by(yale)
      p = item!(id: "inst-p", label: "From Princeton", pages: 1) |> owned_by(princeton)
      item!(id: "inst-none", label: "Nobody's", pages: 1)
      %{yale: yale, y: y, p: p}
    end

    test "cards name the item's institution", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/")
      assert has_element?(view, "#institution-inst-y", "Yale University")
      assert has_element?(view, "#institution-inst-p", "Princeton University")
      refute has_element?(view, "#institution-inst-none")
    end

    test "filters by institution and round-trips the URL", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/")

      assert has_element?(
               view,
               "#library-institution option[value='yale.edu']",
               "Yale University (1)"
             )

      view |> form("#library-filters", %{"institution" => "yale.edu"}) |> render_change()
      assert_patch(view, ~p"/?institution=yale.edu")
      assert has_element?(view, "#items-inst-y")
      refute has_element?(view, "#items-inst-p")
      assert has_element?(view, "#status-all", "1")

      view |> element("#clear-filters") |> render_click()
      assert has_element?(view, "#items-inst-p")
    end

    test "an unknown institution in the URL shows nothing, and keeps the choice", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/?institution=Nowhere.EDU")
      assert has_element?(view, "#no-results")
      assert has_element?(view, "#library-institution option[value='nowhere.edu'][selected]")
    end

    test "the item page names the institution", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/inst-y")
      assert has_element?(view, "#item-institution", "Yale University")

      refute has_element?(view, "#item-homepage")

      {:ok, view, _} = live(conn, ~p"/items/inst-none")
      refute has_element?(view, "#item-institution")
    end

    test "the item page sends readers to the holding library's own page", %{conn: conn} do
      page = "https://collections.library.yale.edu/catalog/1"

      GlamScribe.Repo.update_all(
        from(i in GlamScribe.Library.Item, where: i.id in ["inst-y", "inst-none"]),
        set: [homepage: page, holding: "Beinecke Library"]
      )

      {:ok, view, _} = live(conn, ~p"/items/inst-y")
      assert has_element?(view, "#item-holding", "Beinecke Library")

      assert has_element?(
               view,
               "#item-homepage[href='#{page}'][target='_blank']",
               "View at Yale University"
             )

      # no institution of ours: still linked
      {:ok, view, _} = live(conn, ~p"/items/inst-none")
      assert has_element?(view, "#item-homepage", "View at the holding institution")
      refute has_element?(view, "#item-holding")
    end
  end

  test "with one institution the library filter stays out of the way", %{conn: conn} do
    item!(id: "solo", pages: 1) |> owned_by(Institutions.get_by_domain("princeton.edu"))
    {:ok, view, _} = live(conn, ~p"/")
    refute has_element?(view, "#library-institution")
  end
end
