defmodule GlamScribeWeb.Api.ManifestRequestControllerTest do
  use GlamScribeWeb.ConnCase, async: true
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  alias GlamScribe.{HTTPStub, Institutions, ManifestRequests, RateLimiter, Repo, Volunteer}
  alias GlamScribe.Library.Item
  alias GlamScribe.Workers.IngestRequest

  @yale "https://collections.library.yale.edu/manifests/2002826"

  # its own client address per test: the per-IP limit is global
  setup %{conn: conn} do
    n = System.unique_integer([:positive])
    ip = {198, 51, rem(div(n, 250), 250), rem(n, 250) + 1}
    test = self()

    HTTPStub.stub(fn c ->
      send(test, {:http, c.request_path})
      Plug.Conn.send_resp(c, 404, "")
    end)

    %{
      conn: conn |> Map.put(:remote_ip, ip) |> put_req_header("accept", "application/json"),
      ip: ip
    }
  end

  defp from(ip), do: Map.put(build_conn(), :remote_ip, ip)

  test "a new institution's request waits for approval; its status is readable", %{
    conn: conn,
    ip: ip
  } do
    conn = post(conn, ~p"/api/v1/manifest_requests", %{url: @yale, note: "a travel book"})
    assert %{"id" => id, "status" => "pending", "item" => nil} = body = json_response(conn, 201)
    assert body["url"] == @yale

    assert body["institution"] == %{
             "domain" => "yale.edu",
             "name" => "Yale",
             "status" => "pending"
           }

    assert body["status_url"] =~ "/api/v1/manifest_requests/#{id}"
    assert body["page_url"] =~ "/request/#{id}"
    assert get_resp_header(conn, "location") == [body["status_url"]]
    # nothing fetched or enqueued for an institution nobody approved
    refute_received {:http, _}
    refute_enqueued(worker: IngestRequest)

    # asking again for a URL that is waiting returns the same request
    again = post(from(ip), ~p"/api/v1/manifest_requests", %{url: @yale})
    assert json_response(again, 201)["id"] == id

    shown = get(build_conn(), ~p"/api/v1/manifest_requests/#{id}") |> json_response(200)
    assert shown == body
    # the admin-only note isn't echoed
    refute Map.has_key?(shown, "note")
  end

  test "an approved institution's request is enqueued; a known item is linked", %{
    conn: conn,
    ip: ip
  } do
    inst = Institutions.ensure_requested("yale.edu")
    {:ok, _} = Institutions.approve(inst, "admin@example.edu")

    conn = post(conn, ~p"/api/v1/manifest_requests", %{url: @yale})
    assert %{"status" => "pending"} = json_response(conn, 201)
    assert_enqueued(worker: IngestRequest)

    Repo.insert!(%Item{id: "yale-1", label: "A Voyage", manifest_url: @yale <> "1"})
    conn = post(from(ip), ~p"/api/v1/manifest_requests", %{url: @yale <> "1"})
    assert %{"status" => "queued", "item" => item} = json_response(conn, 201)
    assert item["id"] == "yale-1" and item["label"] == "A Voyage"
    assert item["url"] =~ "/items/yale-1"
  end

  test "bad requests explain themselves", %{conn: conn} do
    for {params, field} <- [
          {%{}, "url"},
          {%{url: "http://example.edu/m.json"}, "url"},
          {%{url: "https://example.com/m.json"}, "url"},
          {%{url: ["x"]}, "url"},
          {%{url: @yale, email: "nope"}, "email"}
        ] do
      body = post(conn, ~p"/api/v1/manifest_requests", params) |> json_response(422)
      assert body["error"] == "invalid_request"
      assert [_ | _] = body["details"][field], inspect(params)
    end

    assert get(conn, ~p"/api/v1/manifest_requests/nope") |> json_response(404) ==
             %{"error" => "not_found"}
  end

  test "the per-address limit answers 429 with Retry-After", %{conn: conn, ip: ip} do
    key = {:manifest_request, ip |> :inet.ntoa() |> to_string()}
    for _ <- 1..ManifestRequests.per_ip_per_hour(), do: RateLimiter.hit(key, 1000, 3_600_000)

    conn = post(conn, ~p"/api/v1/manifest_requests", %{url: @yale})
    assert %{"error" => "rate_limited", "retry_after" => secs} = json_response(conn, 429)
    assert get_resp_header(conn, "retry-after") == [to_string(secs)]
  end

  describe "with a token" do
    setup %{ip: ip} do
      # this address has used up its own limit
      key = {:manifest_request, ip |> :inet.ntoa() |> to_string()}
      for _ <- 1..ManifestRequests.per_ip_per_hour(), do: RateLimiter.hit(key, 1000, 3_600_000)
      :ok
    end

    defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

    defp ask(conn, n),
      do: post(conn, ~p"/api/v1/manifest_requests", %{url: @yale <> "#{n}"})

    test "an admin-issued token has its own, larger limit", %{conn: conn} do
      name = "bulk-#{System.unique_integer([:positive])}"
      {:ok, _, token} = Volunteer.issue_cli_token(name, "admin@example.edu")

      assert ask(conn, 0) |> json_response(429)
      assert ask(bearer(conn, token), 1) |> json_response(201)

      # counted per token, up to :trusted_per_hour
      key = {:manifest_request_token, name}
      for _ <- 2..ManifestRequests.trusted_per_hour(), do: RateLimiter.hit(key, 1000, 3_600_000)
      assert %{"error" => "rate_limited"} = ask(bearer(conn, token), 2) |> json_response(429)
    end

    test "a browser token changes nothing; bad and suspended tokens are refused",
         %{conn: conn} do
      {:ok, _, browser} = Volunteer.register("Browser#{System.unique_integer([:positive])}")
      assert ask(bearer(conn, browser), 1) |> json_response(429)

      assert ask(bearer(conn, "nope"), 1) |> json_response(401) == %{"error" => "unauthorized"}

      assert ask(put_req_header(conn, "authorization", "Basic x"), 1) |> json_response(401)

      {:ok, account, cli} =
        Volunteer.issue_cli_token("gone-#{System.unique_integer([:positive])}", "a@b.edu")

      {:ok, _} = Volunteer.suspend_account(account.id, "a@b.edu")
      assert ask(bearer(conn, cli), 1) |> json_response(403) == %{"error" => "suspended"}
    end
  end
end
