defmodule GlamScribeWeb.ContributeInstitutionsTest do
  @moduledoc "The contribute page's \"whose pages?\" choice."
  # app env (the browser worker is served)
  use GlamScribeWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import GlamScribe.LibraryFixtures, only: [item!: 1]
  import GlamScribe.TestEnv

  alias GlamScribe.{Institutions, Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  setup do
    put_env(:serve_browser_worker, true)
    yale = Institutions.ensure_approved("yale.edu", "admin")
    {:ok, yale} = Institutions.rename(yale, "Yale University")
    item!(id: "c-yale", pages: 3, pipeline: "auto")
    Repo.update_all(from(i in Item, where: i.id == "c-yale"), set: [institution_id: yale.id])
    Volunteer.offer_item("c-yale")
    {:ok, _, token} = Volunteer.issue_cli_token("reader", "admin@example.com")
    %{token: token}
  end

  defp signed_in(conn, token) do
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token})
    render_hook(view, "capabilities", %{"webgpu" => true})
    view
  end

  test "lists institutions with waiting pages; none ticked means any", %{conn: conn, token: token} do
    view = signed_in(conn, token)
    assert has_element?(view, "#institution-choice legend", "Whose pages?")
    assert has_element?(view, "#institution-hint", "any institution")

    assert has_element?(
             view,
             "#institution-choice input[name='run[institutions][]'][value='yale.edu'][aria-describedby='institution-hint']"
           )

    assert has_element?(view, "[id='institution-yale.edu']", "Yale University")
    assert has_element?(view, "[id='institution-yale.edu']", "3 pages waiting")
    refute has_element?(view, "#institution-choice input[checked]")

    view
    |> form("#run-form", run: %{models: ["tpendragon/LightOnOCR-3-1B-ONNX"]})
    |> render_submit()

    assert_push_event(view, "start", %{institutions: []})
  end

  test "the choice is sent to the worker and remembered", %{conn: conn, token: token} do
    view = signed_in(conn, token)

    view
    |> form("#run-form",
      run: %{models: ["tpendragon/LightOnOCR-3-1B-ONNX"], institutions: ["yale.edu"]}
    )
    |> render_submit()

    assert_push_event(view, "start", %{token: ^token, institutions: ["yale.edu"]})
    assert has_element?(view, "#institution-choice input[value='yale.edu'][checked][disabled]")
  end

  test "a saved preference is restored, and a stale one can still be unticked", %{
    conn: conn,
    token: token
  } do
    view = signed_in(conn, token)
    render_hook(view, "institutions_pref", %{"institutions" => ["yale.edu", "gone.edu", 7, ""]})

    assert has_element?(view, "#institution-choice input[value='yale.edu'][checked]")
    assert has_element?(view, "[id='institution-gone.edu']", "0 pages waiting")
    assert has_element?(view, "#institution-choice input[value='gone.edu'][checked]")

    render_hook(view, "institutions_pref", %{"institutions" => "not a list"})
    refute has_element?(view, "#institution-choice input[checked]")
  end

  test "nothing waiting anywhere says so", %{conn: conn, token: token} do
    Repo.update_all(Page, set: [status: "done"])
    view = signed_in(conn, token)
    assert has_element?(view, "#no-institutions")
  end
end
