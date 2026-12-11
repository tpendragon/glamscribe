defmodule GlamScribe.VolunteerCachedDemandTest do
  @moduledoc """
  The workers' demand poll is served from a short cache, one entry per
  institution preference: every worker polls it, and its counts read most
  of the open pages.
  """
  # the cache and its config are global
  use GlamScribe.DataCase, async: false

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Institutions, Repo, Volunteer}
  alias GlamScribe.Library.Item
  alias GlamScribe.Volunteer.SummaryCache

  setup do
    old = Application.get_env(:glam_scribe, SummaryCache)
    Application.put_env(:glam_scribe, SummaryCache, Keyword.put(old, :demand_interval_ms, 60_000))

    on_exit(fn ->
      Application.put_env(:glam_scribe, SummaryCache, old)
      :ets.match_delete(SummaryCache, {{:demand, :_}, :_, :_})
    end)

    princeton = Institutions.get_by_domain("princeton.edu")
    yale = Institutions.ensure_approved("yale.edu", "admin")
    %{princeton: princeton, yale: yale}
  end

  defp offered!(id, inst, pages) do
    item = item!(id: id, pages: pages, pipeline: "auto")
    Repo.update_all(from(i in Item, where: i.id == ^item.id), set: [institution_id: inst.id])
    Volunteer.offer_item(item.id)
  end

  test "served from the cache until it's stale, per preference", %{princeton: p, yale: y} do
    offered!("a-p", p, 2)
    assert %{to_route: 2} = Volunteer.cached_demand(nil)
    assert %{to_route: 2} = Volunteer.cached_demand(["princeton.edu"])

    offered!("b-y", y, 3)

    # cached: the new pages aren't counted yet
    assert %{to_route: 2} = Volunteer.cached_demand(nil)
    assert %{to_route: 2} = Volunteer.cached_demand(["princeton.edu"])
    # the same preference spelled differently is the same entry
    assert %{to_route: 2} = Volunteer.cached_demand(["Princeton.edu", "nowhere.example"])
    # another preference is its own entry
    assert %{to_route: 3} = Volunteer.cached_demand(["yale.edu"])
    # domains that aren't ours all share one entry: no work
    assert %{to_route: 0} = Volunteer.cached_demand(["x.example"])
    assert %{to_route: 0} = Volunteer.cached_demand(["y.example"])
    assert :ets.match(SummaryCache, {{:demand, :"$1"}, :_, :_}) |> length() == 4

    # demand/2 itself isn't cached
    assert %{to_route: 5} = Volunteer.demand()
  end

  test "the API answers from the cache", %{princeton: p} do
    offered!("a-p", p, 1)
    assert %{to_route: 1} = Volunteer.cached_demand(nil)
    offered!("a-q", p, 1)

    {:ok, _, token} = Volunteer.register("tab-#{System.unique_integer([:positive])}")

    body =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> Phoenix.ConnTest.dispatch(GlamScribeWeb.Endpoint, :get, "/api/v1/demand")
      |> Phoenix.ConnTest.json_response(200)

    assert body["to_route"] == 1
  end
end
