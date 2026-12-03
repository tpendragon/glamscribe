defmodule GlamScribeWeb.Admin.RequestsLiveTest do
  use GlamScribeWeb.ConnCase, async: true
  use Oban.Testing, repo: GlamScribe.Repo

  import Phoenix.LiveViewTest

  alias GlamScribe.{Institutions, Repo}
  alias GlamScribe.Library.ManifestRequest
  alias GlamScribe.Workers.IngestRequest

  defp request!(inst, url, attrs \\ []) do
    Repo.insert!(
      struct(
        %ManifestRequest{
          public_id: Base.url_encode64(:crypto.strong_rand_bytes(9)),
          url: url,
          institution_id: inst.id
        },
        attrs
      )
    )
  end

  describe "gates" do
    test "anonymous visitors and non-admins are turned away", %{conn: conn} do
      assert redirected_to(get(conn, ~p"/admin/requests")) == ~p"/"
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/admin/requests")

      conn = log_in_admin(conn, "visitor@example.com")
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/admin/requests")

      assert {:error, {:redirect, %{to: "/"}}} =
               live_isolated(build_conn(), GlamScribeWeb.Admin.RequestsLive)
    end
  end

  describe "admins" do
    @describetag :admin

    setup do
      yale = Institutions.ensure_requested("yale.edu")

      r1 =
        request!(yale, "https://collections.library.yale.edu/manifests/1",
          note: "Diary",
          email: "fan@example.org"
        )

      r2 = request!(yale, "https://collections.library.yale.edu/manifests/2")
      %{yale: yale, r1: r1, r2: r2}
    end

    test "are linked from the admin page", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/admin")
      assert has_element?(view, "#admin-nav a[href='/admin/requests']")
    end

    test "see pending domains with counts and samples, and requests with notes", %{
      conn: conn,
      yale: yale,
      r1: r1
    } do
      {:ok, view, _} = live(conn, ~p"/admin/requests")
      assert has_element?(view, "#domain-#{yale.id}", "yale.edu")
      assert has_element?(view, "#domain-#{yale.id}", "2 requests")
      assert has_element?(view, "#domain-#{yale.id}", "manifests/1")
      assert has_element?(view, "#requests-#{r1.id}", "Diary")
      assert has_element?(view, "#requests-#{r1.id}", "fan@example.org")
      assert has_element?(view, "#institution-#{yale.id}", "pending")
    end

    test "finished requests show their item or error", %{conn: conn} do
      princeton = Institutions.get_by_domain("princeton.edu")

      Repo.insert!(%GlamScribe.Library.Item{
        id: "done-item",
        manifest_url: "https://figgy.princeton.edu/q"
      })

      q =
        request!(princeton, "https://figgy.princeton.edu/q",
          status: "queued",
          item_id: "done-item"
        )

      f =
        request!(princeton, "https://figgy.princeton.edu/f",
          status: "failed",
          error: "The website took too long to answer."
        )

      {:ok, view, _} = live(conn, ~p"/admin/requests")
      assert has_element?(view, "#requests-#{q.id} a[href='/items/done-item']")
      assert has_element?(view, "#requests-#{f.id}", "too long")
      refute has_element?(view, "#reject-request-#{q.id}")
      refute has_element?(view, "#retry-request-#{q.id}")
      assert has_element?(view, "#institution-#{princeton.id}", "approved")

      # a failed request can be tried again: pending, enqueued, error cleared
      view |> element("#retry-request-#{f.id}") |> render_click()
      assert has_element?(view, "#flash-info", "Trying https://figgy.princeton.edu/f again")
      assert %{status: "pending", error: nil} = Repo.reload(f)
      assert_enqueued(worker: IngestRequest, args: %{request_id: f.id})
      refute has_element?(view, "#retry-request-#{f.id}")

      render_click(view, "retry_request", %{"id" => to_string(f.id)})
      assert has_element?(view, "#flash-error", "pending, not failed")
      render_click(view, "retry_request", %{"id" => "nope"})
      assert has_element?(view, "#flash-error", "No such request")
    end

    test "approve enqueues the domain's requests", %{conn: conn, yale: yale, r1: r1, r2: r2} do
      {:ok, view, _} = live(conn, ~p"/admin/requests")
      view |> element("#approve-#{yale.id}") |> render_click()

      assert has_element?(view, "#flash-info", "Approved yale.edu")
      refute has_element?(view, "#domain-#{yale.id}")
      assert has_element?(view, "#pending-domains-empty")
      assert Repo.reload(yale).approved_by == admin_email()
      assert_enqueued(worker: IngestRequest, args: %{request_id: r1.id})
      assert_enqueued(worker: IngestRequest, args: %{request_id: r2.id})

      # spaced out, so the library isn't sent them all at once
      [first, second] =
        all_enqueued(worker: IngestRequest) |> Enum.sort_by(& &1.args["request_id"])

      assert DateTime.diff(second.scheduled_at, first.scheduled_at) in 19..21
    end

    test "reject turns down the domain and its requests", %{conn: conn, yale: yale, r1: r1} do
      {:ok, view, _} = live(conn, ~p"/admin/requests")
      view |> element("#reject-domain-#{yale.id}") |> render_click()

      assert has_element?(view, "#flash-info", "Rejected yale.edu")
      assert Repo.reload(yale).status == "rejected"
      assert Repo.reload(r1).status == "rejected"
      refute has_element?(view, "#reject-request-#{r1.id}")
      refute_enqueued(worker: IngestRequest)
    end

    test "a single request can be rejected", %{conn: conn, r1: r1, r2: r2} do
      {:ok, view, _} = live(conn, ~p"/admin/requests")
      view |> element("#reject-request-#{r1.id}") |> render_click()

      assert has_element?(view, "#flash-info", "Rejected the request")
      assert %{status: "rejected", decided_by: "admin@example.com"} = Repo.reload(r1)
      assert Repo.reload(r2).status == "pending"

      # stale or forged ids
      render_click(view, "reject_request", %{"id" => to_string(r1.id)})
      assert has_element?(view, "#flash-error", "already rejected")
      render_click(view, "reject_request", %{"id" => "nope"})
      assert has_element?(view, "#flash-error", "No such request")
      render_click(view, "approve", %{"id" => "999999"})
      assert has_element?(view, "#flash-error", "No such institution")
    end

    test "institutions can be renamed", %{conn: conn, yale: yale} do
      {:ok, view, _} = live(conn, ~p"/admin/requests")
      view |> element("#edit-name-#{yale.id}") |> render_click()
      assert has_element?(view, "#rename-form")

      view |> form("#rename-form", institution: %{name: ""}) |> render_submit()
      assert has_element?(view, "#rename-form")
      assert Repo.reload(yale).name == "Yale"

      view |> form("#rename-form", institution: %{name: "Yale University"}) |> render_submit()
      assert has_element?(view, "#flash-info", "Yale University")
      refute has_element?(view, "#rename-form")
      assert has_element?(view, "#institution-#{yale.id}", "Yale University")

      view |> element("#edit-name-#{yale.id}") |> render_click()
      view |> element("#rename-cancel") |> render_click()
      refute has_element?(view, "#rename-form")
    end
  end
end
