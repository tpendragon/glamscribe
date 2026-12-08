defmodule GlamScribeWeb.AdminGatesTest do
  @moduledoc """
  Every admin-only action on otherwise public pages, for anonymous
  visitors, a session whose email isn't an admin's, and admins: controls
  hidden, events sent by hand refused, routes redirected.
  """
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GlamScribe.{Library, Repo}
  alias GlamScribe.Library.{Item, Page}

  @item_id "aaaaaaaa-2222-3333-4444-555555555555"

  defp seed_item(_) do
    item =
      Repo.insert!(%Item{
        id: @item_id,
        label: "Gated Book",
        manifest_url: "https://example.org/manifest",
        pipeline: "chandra-page",
        status: "done",
        page_count: 1
      })

    Repo.insert!(%Page{
      item_id: item.id,
      canvas_index: 0,
      label: "p1",
      image_service: "https://iiif.example.org/iiif/2/img0",
      width: 1000,
      height: 1500,
      status: "done",
      pipeline: "volunteer:chandra-page",
      route: %{"pipeline" => "chandra-page", "reason" => "English print"},
      text: "Read on the command line",
      regions: []
    })

    %{item: item}
  end

  defp non_admin(conn), do: log_in_admin(conn, "visitor@example.com")

  describe "item reprocessing" do
    setup :seed_item

    for {who, prep} <- [anonymous: &Function.identity/1, non_admin: &__MODULE__.non_admin_conn/1] do
      test "#{who}: no reprocess form, and a hand-sent event is refused", %{conn: conn} do
        conn = unquote(prep).(conn)
        {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")
        refute has_element?(view, "#reprocess-form")

        render_submit(view, "reprocess", %{"reprocess" => %{"pipeline" => "glm"}})
        assert has_element?(view, "#flash-error", "Only admins")
        assert Library.get_item!(@item_id).pipeline == "chandra-page"
      end

      test "#{who}: non-browser pipeline names are hidden", %{conn: conn} do
        conn = unquote(prep).(conn)
        {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")
        assert has_element?(view, "#page-pipeline", "Read by another model")
        # routing is an admin detail
        refute has_element?(view, "#page-route")
        refute render(view) =~ "chandra-page"
        # no link to the source manifest (scrapers); GlamScribe's own is offered
        refute has_element?(view, "#source-manifest")
        refute render(view) =~ "figgy.princeton.edu"
        assert has_element?(view, "#iiif-manifest")
      end
    end

    @tag :admin
    test "admins reprocess with a chosen browser pipeline and see every name", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")
      assert has_element?(view, "#page-pipeline", "volunteer:chandra-page")
      # volunteers read in browsers only: no command-line models to pick
      refute has_element?(view, "#reprocess-pipeline option[value='chandra-page']")
      assert has_element?(view, "#source-manifest[href='https://example.org/manifest']")

      view
      |> form("#reprocess-form", reprocess: %{pipeline: "browser-chandra2"})
      |> render_submit()

      assert has_element?(view, "#flash-info", "browser-chandra2")
      assert Library.get_item!(@item_id).pipeline == "browser-chandra2"

      for bad <- ["evil", "glm"] do
        render_submit(view, "reprocess", %{"reprocess" => %{"pipeline" => bad}})
        assert has_element?(view, "#flash-error", "Unknown pipeline #{bad}")
      end
    end

    @tag :admin
    test "admins can send an item to a browser model", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")

      for p <- GlamScribe.Models.browser_pipelines() do
        assert has_element?(
                 view,
                 "#reprocess-pipeline optgroup[label='Browser models'] option[value='#{p}']"
               )
      end

      view
      |> form("#reprocess-form", reprocess: %{pipeline: "browser-chandra2"})
      |> render_submit()

      assert has_element?(view, "#flash-info", "browser-chandra2")
      assert Library.get_item!(@item_id).pipeline == "browser-chandra2"
    end
  end

  describe "item deletion" do
    setup :seed_item

    for {who, prep} <- [anonymous: &Function.identity/1, non_admin: &__MODULE__.non_admin_conn/1] do
      test "#{who}: no Delete button, and a hand-sent event is refused", %{conn: conn} do
        conn = unquote(prep).(conn)
        {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")
        refute has_element?(view, "#delete-item")

        render_click(view, "delete_item", %{})
        assert has_element?(view, "#flash-error", "Only admins")
        assert Repo.get(Item, @item_id)
      end
    end

    @tag :admin
    test "admins delete an item and land in the library", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")
      assert has_element?(view, "#delete-item[data-confirm*='Gated Book']")

      {:ok, library, _} =
        view |> element("#delete-item") |> render_click() |> follow_redirect(conn, "/")

      assert has_element?(library, "#flash-info", "Deleted “Gated Book”")
      refute Repo.get(Item, @item_id)
    end

    @tag :admin
    test "deleted meanwhile (another tab): the click says so", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")
      Repo.delete!(Repo.get!(Item, @item_id))

      {:ok, library, _} =
        view |> render_click("delete_item", %{}) |> follow_redirect(conn, "/")

      assert has_element?(library, "#flash-error", "Already deleted.")
    end

    test "viewers of a deleted item are sent to the library", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/items/#{@item_id}")
      {:ok, _} = Library.delete_item(@item_id)
      assert_redirect(view, "/")
    end
  end

  describe "eval queue" do
    for {who, prep} <- [anonymous: &Function.identity/1, non_admin: &__MODULE__.non_admin_conn/1] do
      test "#{who}: can watch, can't enqueue or cancel", %{conn: conn} do
        conn = unquote(prep).(conn)
        {:ok, job} = GlamScribe.Evals.enqueue("glm")
        {:ok, view, _} = live(conn, ~p"/evals/queue")

        refute has_element?(view, "#enqueue-form")
        refute has_element?(view, "#cancel-#{job.id}")

        render_submit(view, "enqueue", %{"pipeline" => "glm"})
        assert has_element?(view, "#flash-error", "Only admins")
        render_click(view, "cancel", %{"id" => to_string(job.id)})

        assert [%{id: id, state: "available"}] = GlamScribe.Evals.queued_jobs()
        assert id == job.id
      end
    end

    @tag :admin
    test "admins enqueue and cancel runs", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/evals/queue")
      assert has_element?(view, "#start-run")

      view
      |> form("#enqueue-form", %{"pipeline" => "glm", "only" => "en, ru", "notes" => "n"})
      |> render_submit()

      assert has_element?(view, "#flash-info", "Queued glm")
      [job] = GlamScribe.Evals.queued_jobs()
      assert job.args["categories"] == ["en", "ru"]

      view |> element("#cancel-#{job.id}") |> render_click()
      assert GlamScribe.Evals.queued_jobs() == []

      render_submit(view, "enqueue", %{"pipeline" => "evil"})
      assert has_element?(view, "#flash-error", "Unknown pipeline")
      render_click(view, "cancel", %{"id" => "not-a-number"})
    end
  end

  describe "operator dashboards" do
    for path <- ["/oban", "/dev/dashboard"] do
      test "#{path} redirects anonymous visitors home", %{conn: conn} do
        conn = get(conn, unquote(path))
        assert redirected_to(conn) == ~p"/"
      end

      test "#{path} redirects non-admin sessions home", %{conn: conn} do
        conn = conn |> non_admin() |> get(unquote(path))
        assert redirected_to(conn) == ~p"/"
      end
    end

    @tag :admin
    test "LiveDashboard opens for admins", %{conn: conn} do
      conn = get(conn, "/dev/dashboard")
      assert redirected_to(conn) =~ "/dev/dashboard/home"
      assert {:ok, _view, _html} = live(recycle(conn), redirected_to(conn))
    end

    @tag :admin
    test "admins get past the gates into Oban Web", %{conn: conn} do
      # the route's pipelines without the dashboard itself, which can't start
      # in tests (Oban runs without its metrics, testing: :manual)
      conn = conn |> bypass_through(GlamScribeWeb.Router, [:browser, :admin]) |> get("/oban")
      refute conn.halted

      scope = GlamScribeWeb.ObanResolver.resolve_user(conn)
      assert GlamScribeWeb.ObanResolver.resolve_access(scope) == :all
    end

    test "Oban Web's resolver forbids non-admins" do
      assert GlamScribeWeb.ObanResolver.resolve_access(nil) == {:forbidden, "/"}

      assert GlamScribeWeb.ObanResolver.resolve_access(%GlamScribe.Accounts.Scope{
               email: "a@b.c",
               admin?: true
             }) == :all
    end
  end

  @doc false
  def non_admin_conn(conn), do: non_admin(conn)
end
