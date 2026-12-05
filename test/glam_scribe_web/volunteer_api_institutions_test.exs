defmodule GlamScribeWeb.VolunteerApiInstitutionsTest do
  @moduledoc "The `institutions` preference on POST /api/v1/leases and GET /api/v1/demand."
  use GlamScribeWeb.ConnCase, async: true

  import Ecto.Query
  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Institutions, Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  setup do
    yale = Institutions.ensure_approved("yale.edu", "admin")
    princeton = Institutions.get_by_domain("princeton.edu")

    for {id, inst} <- [{"a-princeton", princeton}, {"b-yale", yale}] do
      item!(id: id, pages: 1, pipeline: "auto")
      Repo.update_all(from(i in Item, where: i.id == ^id), set: [institution_id: inst.id])
      Volunteer.offer_item(id)
    end

    Repo.update_all(Page, set: [route: %{"pipeline" => "glm-gguf", "reason" => "x"}])

    {:ok, _, cli} =
      Volunteer.issue_cli_token("cli-#{System.unique_integer([:positive])}", "admin@example.com")

    {:ok, _, browser} = Volunteer.register("tab-#{System.unique_integer([:positive])}")
    %{cli: cli, browser: browser}
  end

  defp authed(token), do: put_req_header(build_conn(), "authorization", "Bearer " <> token)

  defp lease(token, body), do: token |> authed() |> post(~p"/api/v1/leases", body)

  test "leases only the preferred institutions' pages; nothing waiting is a 204", %{cli: cli} do
    body = %{"pipelines" => ["glm-gguf"], "institutions" => ["yale.edu"]}
    assert %{"item_id" => "b-yale"} = cli |> lease(body) |> json_response(200)
    # Yale's only page is leased: another reader who wants only Yale gets nothing
    {:ok, _, other} = Volunteer.issue_cli_token("cli-other", "admin@example.com")
    assert other |> lease(body) |> Map.fetch!(:status) == 204

    # no preference: anything
    assert %{"item_id" => "a-princeton"} =
             cli |> lease(%{"pipelines" => ["glm-gguf"]}) |> json_response(200)
  end

  test "unknown domains are ignored (no work); malformed lists are a 422", %{cli: cli} do
    assert cli
           |> lease(%{"pipelines" => ["glm-gguf"], "institutions" => ["nope.edu"]})
           |> Map.fetch!(:status) == 204

    for bad <- ["yale.edu", [1], [String.duplicate("x", 65)], List.duplicate("a.edu", 33)] do
      resp = lease(cli, %{"pipelines" => ["glm-gguf"], "institutions" => bad})
      assert json_response(resp, 422) == %{"error" => "invalid_institutions"}
    end
  end

  test "avoid_hosts: other hosts' pages meanwhile; a malformed list is a 422", %{cli: cli} do
    Repo.update_all(from(p in Page, where: p.item_id == "b-yale"),
      set: [image_service: "https://images.yale.edu/iiif/x"]
    )

    # (a name that isn't a host is ignored)
    body = %{"pipelines" => ["glm-gguf"], "avoid_hosts" => ["iiif.example.org", "x%"]}
    assert %{"item_id" => "b-yale"} = cli |> lease(body) |> json_response(200)

    resp = lease(cli, %{"pipelines" => ["glm-gguf"], "avoid_hosts" => "iiif.example.org"})
    assert json_response(resp, 422) == %{"error" => "invalid_avoid_hosts"}
  end

  test "demand narrows to the preference (comma list or array)", %{cli: cli, browser: browser} do
    all = cli |> authed() |> get(~p"/api/v1/demand") |> json_response(200)
    assert [%{"pipeline" => "glm-gguf", "waiting" => 2}] = all["pipelines"]

    yale = cli |> authed() |> get("/api/v1/demand?institutions=yale.edu") |> json_response(200)
    assert [%{"waiting" => 1}] = yale["pipelines"]

    both =
      cli
      |> authed()
      |> get("/api/v1/demand?institutions[]=yale.edu&institutions[]=princeton.edu")
      |> json_response(200)

    assert [%{"waiting" => 2}] = both["pipelines"]

    # browser tokens get the public view, narrowed the same way
    public =
      browser |> authed() |> get("/api/v1/demand?institutions=yale.edu") |> json_response(200)

    assert public["non_browser_waiting"] == 1

    assert cli |> authed() |> get("/api/v1/demand?institutions[a]=x") |> json_response(422) ==
             %{"error" => "invalid_institutions"}
  end
end
