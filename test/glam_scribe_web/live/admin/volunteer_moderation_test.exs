defmodule GlamScribeWeb.Admin.VolunteerModerationTest do
  @moduledoc "Suspending volunteers and rolling back their contributions on /admin."
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Accounts.Scope
  alias GlamScribe.Library.{Item, Page}

  @browser "browser-lighton3-1b"

  setup do
    {:ok, bea, bea_token} = Volunteer.register("Bea")
    {:ok, lab, _} = Volunteer.issue_cli_token("lab", "admin@example.com")
    %{bea: bea, bea_token: bea_token, lab: lab}
  end

  defp read_a_page(worker) do
    Repo.insert!(%Item{
      id: "item-m",
      label: "Book",
      manifest_url: "https://example.org/m.json",
      status: "processing"
    })

    page =
      Repo.insert!(%Page{
        item_id: "item-m",
        canvas_index: 0,
        status: "offered",
        route: %{"pipeline" => @browser}
      })

    {:ok, _} = Volunteer.lease(worker, pipelines: [@browser])
    {:ok, _} = Volunteer.submit(worker, page.id, %{"text" => "Vandalism", "pipeline" => @browser})
    page
  end

  @tag :admin
  test "lists volunteers with their readings and finds them by name", %{
    conn: conn,
    bea: bea,
    lab: lab
  } do
    {:ok, view, _} = live(conn, ~p"/admin")
    assert has_element?(view, "#volunteer-#{bea.id}", "browser")
    assert has_element?(view, "#volunteer-#{lab.id}", "command line")

    view |> form("#volunteer-search", volunteers: %{q: "be"}) |> render_change()
    assert has_element?(view, "#volunteer-#{bea.id}")
    refute has_element?(view, "#volunteer-#{lab.id}")

    view |> form("#volunteer-search", volunteers: %{q: "nobody"}) |> render_submit()
    assert has_element?(view, "#volunteers-empty")
  end

  @tag :admin
  test "suspend and unsuspend", %{conn: conn, bea: bea, bea_token: token} do
    {:ok, view, _} = live(conn, ~p"/admin")

    view |> element("#suspend-#{bea.id}") |> render_click()
    assert has_element?(view, "#flash-info", "Suspended Bea")
    assert has_element?(view, "#suspended-#{bea.id}")
    assert Volunteer.authenticate(token) == {:error, :suspended}
    assert Repo.reload!(bea).suspended_by == admin_email()

    view |> element("#unsuspend-#{bea.id}") |> render_click()
    assert has_element?(view, "#flash-info", "Bea may contribute again")
    refute has_element?(view, "#suspended-#{bea.id}")
    assert {:ok, _} = Volunteer.authenticate(token)
  end

  @tag :admin
  test "roll back a worker's readings", %{conn: conn, lab: lab} do
    page = read_a_page("lab")
    assert Repo.get!(Page, page.id).text == "Vandalism"

    {:ok, view, _} = live(conn, ~p"/admin")
    assert has_element?(view, "#volunteer-#{lab.id} td", "1")
    view |> element("#rollback-#{lab.id}") |> render_click()
    assert has_element?(view, "#flash-info", "1 readings rejected, 1 pages re-settled")

    page = Repo.get!(Page, page.id)
    assert page.status == "offered" and page.text == nil
  end

  @tag :admin
  test "unknown volunteers", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin")

    for event <- ~w(suspend_volunteer unsuspend_volunteer rollback_volunteer),
        id <- ["-1", "abc"] do
      render_click(view, event, %{"id" => id})
      assert has_element?(view, "#flash-error", "No such volunteer")
    end
  end

  test "moderation events from a non-admin are refused server-side", %{bea: bea, lab: lab} do
    read_a_page("lab")

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, flash: %{}, current_scope: %Scope{email: "x@example.com"}}
    }

    alias GlamScribeWeb.Admin.IngestLive

    for {event, id} <- [
          {"suspend_volunteer", bea.id},
          {"rollback_volunteer", lab.id},
          {"unsuspend_volunteer", bea.id}
        ] do
      assert {:noreply, s} = IngestLive.handle_event(event, %{"id" => to_string(id)}, socket)
      assert s.assigns.flash["error"] =~ "Only admins"
    end

    assert Repo.reload!(bea).suspended_at == nil
    assert [%{status: "accepted"}] = Repo.all(from(c in Volunteer.Contribution))
  end
end
