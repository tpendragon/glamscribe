defmodule GlamScribeWeb.CollectionRequestsTest do
  @moduledoc """
  A request for a IIIF Collection on the requester's status page, the
  admins' list and the API: its title, how its members are doing, and
  each member's way back to it.
  """
  use GlamScribeWeb.ConnCase, async: true
  use Oban.Testing, repo: GlamScribe.Repo

  import Phoenix.LiveViewTest

  alias GlamScribe.{Institutions, Repo}
  alias GlamScribe.Library.{Item, ManifestRequest}
  alias GlamScribe.Workers.IngestRequest

  @site "https://cdm.yale.edu/iiif"

  defp request!(inst, attrs) do
    Repo.insert!(
      struct(
        %ManifestRequest{
          public_id: "r#{System.unique_integer([:positive])}",
          url: "#{@site}/#{System.unique_integer([:positive])}/manifest.json",
          institution_id: inst.id
        },
        attrs
      )
    )
  end

  setup do
    {:ok, yale} = Institutions.approve(Institutions.ensure_requested("yale.edu"), "admin")
    Repo.insert!(%Item{id: "yb-1944", manifest_url: "#{@site}/1", label: "Yearbook 1944"})

    parent = request!(yale, status: "collection", label: "SLU Yearbooks")
    queued = request!(yale, parent_id: parent.id, status: "queued", item_id: "yb-1944")
    waiting = request!(yale, parent_id: parent.id)
    failed = request!(yale, parent_id: parent.id, status: "failed", error: "nope")
    %{parent: parent, queued: queued, waiting: waiting, failed: failed}
  end

  test "the status page lists the collection's members", %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/request/#{ctx.parent.public_id}")
    assert has_element?(view, "#request-status[data-status='collection']")
    assert has_element?(view, "#request-label", "SLU Yearbooks")

    assert has_element?(
             view,
             "#request-collection-counts",
             "3 items · 1 in the library · 1 waiting · 1 we couldn't read"
           )

    assert has_element?(view, "#request-members a[href='/items/yb-1944']", "Yearbook 1944")
    assert has_element?(view, "#request-members a[href='/request/#{ctx.waiting.public_id}']")
    assert has_element?(view, "#request-members", "in the library")
    assert has_element?(view, "#request-members", "waiting")

    # a member's own page leads back
    {:ok, member, _} = live(conn, ~p"/request/#{ctx.waiting.public_id}")
    assert has_element?(member, "#request-parent-link[href='/request/#{ctx.parent.public_id}']")

    # a collection nothing in which could be requested
    empty = request!(Institutions.get_by_domain("yale.edu"), status: "collection", label: "Empty")
    {:ok, view, _} = live(conn, ~p"/request/#{empty.public_id}")
    assert has_element?(view, "#request-collection-counts", "0 items · 0 in the library")
    assert has_element?(view, "#request-members-empty")

    # members that are collections themselves, or turned down
    yale = Institutions.get_by_domain("yale.edu")
    top = request!(yale, status: "collection", label: "Everything")
    request!(yale, parent_id: top.id, status: "collection", label: "Maps")
    request!(yale, parent_id: top.id, status: "rejected")
    {:ok, view, _} = live(conn, ~p"/request/#{top.public_id}")
    assert has_element?(view, "#request-members", "Maps")
    assert has_element?(view, "#request-members", "a collection")
    assert has_element?(view, "#request-members", "turned down")
    assert has_element?(view, "#request-collection-counts", "1 turned down")
  end

  test "a collection request leads to its collection in the library", %{conn: conn} = ctx do
    refute has_element?(
             elem(live(conn, ~p"/request/#{ctx.parent.public_id}"), 1),
             "#request-collection-link"
           )

    {:ok, c} = GlamScribe.ManifestRequests.collect(ctx.parent)

    {:ok, view, _} = live(conn, ~p"/request/#{ctx.parent.public_id}")

    assert has_element?(
             view,
             "#request-collection-link[href='/?collection=#{c.slug}']",
             "SLU Yearbooks"
           )

    body =
      build_conn()
      |> get(~p"/api/v1/manifest_requests/#{ctx.parent.public_id}")
      |> json_response(200)

    assert body["collection"]["slug"] == c.slug
    assert body["collection"]["title"] == "SLU Yearbooks"
    assert body["collection"]["url"] =~ "/?collection=#{c.slug}"
  end

  test "the form says collections are welcome", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/request")
    assert has_element?(view, "#request_url-hint", "IIIF collection")
  end

  @tag :admin
  test "admins see a collection's counts, not its members, and retry its failures",
       %{conn: conn} = ctx do
    {:ok, view, _} = live(conn, ~p"/admin/requests")

    assert has_element?(
             view,
             "#request-members-#{ctx.parent.id}",
             "SLU Yearbooks: 3 items: 1 failed, 1 pending, 1 queued"
           )

    refute has_element?(view, "#requests-#{ctx.waiting.id}")

    view |> element("#retry-members-#{ctx.parent.id}") |> render_click()
    assert render(view) =~ "Trying 1 of its items again."
    assert Repo.reload(ctx.failed).status == "pending"
    assert_enqueued(worker: IngestRequest, args: %{request_id: ctx.failed.id})
    refute has_element?(view, "#retry-members-#{ctx.parent.id}")

    # (a stale button)
    render_click(view, "retry_members", %{"id" => ctx.waiting.id})
    assert render(view) =~ "No such collection request."
  end

  test "the API says how the members are doing, and where a member belongs",
       %{conn: conn} = ctx do
    body =
      conn |> get(~p"/api/v1/manifest_requests/#{ctx.parent.public_id}") |> json_response(200)

    assert body["status"] == "collection"
    assert body["label"] == "SLU Yearbooks"
    assert body["members"] == %{"queued" => 1, "pending" => 1, "failed" => 1}
    assert body["parent"] == nil

    member =
      build_conn()
      |> get(~p"/api/v1/manifest_requests/#{ctx.queued.public_id}")
      |> json_response(200)

    assert member["members"] == nil
    assert member["collection"] == nil
    assert member["parent"] =~ "/api/v1/manifest_requests/#{ctx.parent.public_id}"
  end
end
