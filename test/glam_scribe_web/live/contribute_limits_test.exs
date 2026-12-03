defmodule GlamScribeWeb.ContributeLimitsTest do
  # M2: the contribute page's sign-up limit, client IP and summary load.
  # Sets limits in the app env and resets shared counters: not async.
  use GlamScribeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GlamScribe.{QueryCounter, RateLimiter, Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.SummaryCache

  defp put_config(key, values) do
    old = Application.get_env(:glam_scribe, key)
    Application.put_env(:glam_scribe, key, Keyword.merge(old || [], values))

    on_exit(fn ->
      if old,
        do: Application.put_env(:glam_scribe, key, old),
        else: Application.delete_env(:glam_scribe, key)
    end)
  end

  defp put_ip_header(header) do
    Application.put_env(:glam_scribe, :client_ip_header, header)
    on_exit(fn -> Application.put_env(:glam_scribe, :client_ip_header, nil) end)
  end

  setup do
    RateLimiter.reset()
    put_config(Volunteer, registration: :open, registrations_per_ip_per_hour: 1)
    :ok
  end

  defp join(conn, name) do
    {:ok, view, _} = live(conn, ~p"/contribute")
    view |> form("#join-form", join: %{name: name}) |> render_submit()
    view
  end

  test "the wait is in seconds under a minute and a half, else in whole minutes" do
    assert GlamScribeWeb.ContributeLive.wait(45) == "45 seconds"
    assert GlamScribeWeb.ContributeLive.wait(89) == "89 seconds"
    assert GlamScribeWeb.ContributeLive.wait(90) == "2 minutes"
    assert GlamScribeWeb.ContributeLive.wait(3600) == "60 minutes"
  end

  describe "registrations per IP" do
    test "past the hourly limit the form says to wait; the account isn't created", %{conn: conn} do
      assert conn |> join("First") |> has_element?("#me", "First")

      view = join(build_conn(), "Second")
      refute has_element?(view, "#me")
      assert render(view) =~ "Too many new volunteers from your network"
      # the hourly window resets on the hour: its last 90 seconds say seconds
      assert render(view) =~ ~r/\d+ (minutes|seconds)/
      refute Repo.get_by(Volunteer.Account, name: "Second")
    end

    test "the window resets" do
      t = 7_200_000 * 1_000
      ip = "198.51.100.1"
      assert {:ok, _, _} = Volunteer.register("Ann", ip: ip, now: t)
      assert {:error, {:rate_limited, 3600}} = Volunteer.register("Bob", ip: ip, now: t)
      assert {:ok, _, _} = Volunteer.register("Bob", ip: ip, now: t + 3_600_000)
    end
  end

  describe "the client's IP in the LiveView" do
    test "from a configured x- header the websocket carries" do
      put_ip_header("x-forwarded-for")
      from = &put_req_header(build_conn(), "x-forwarded-for", &1)

      assert from.("203.0.113.5, 10.0.0.1") |> join("Ada") |> has_element?("#me", "Ada")
      # same client again: over the limit
      refute from.("203.0.113.5") |> join("Bea") |> has_element?("#me")
      # another client behind the same proxy
      assert from.("203.0.113.6") |> join("Cy") |> has_element?("#me", "Cy")
    end

    test "from a non-x- header (fly-client-ip), recorded in the session at page load" do
      put_ip_header("fly-client-ip")
      from = &put_req_header(build_conn(), "fly-client-ip", &1)

      conn = get(from.("203.0.113.8"), ~p"/contribute")
      assert get_session(conn, "client_ip") == "203.0.113.8"

      assert from.("203.0.113.8") |> join("Dee") |> has_element?("#me", "Dee")
      refute from.("203.0.113.8") |> join("Eve") |> has_element?("#me")
      assert from.("203.0.113.9") |> join("Fay") |> has_element?("#me", "Fay")
      assert RateLimiter.check({:register, "203.0.113.9"}, 1, 3_600_000) != :ok
    end

    test "without a session address, the websocket's peer" do
      socket = %Phoenix.LiveView.Socket{
        private: %{connect_info: %{peer_data: %{address: {192, 0, 2, 1}}, x_headers: []}}
      }

      assert GlamScribeWeb.ClientIP.from_socket(socket, %{}, "fly-client-ip") == "192.0.2.1"

      assert GlamScribeWeb.ClientIP.from_socket(socket, %{"client_ip" => "192.0.2.9"}) ==
               "192.0.2.9"

      no_info = %Phoenix.LiveView.Socket{private: %{connect_info: %{}}}
      assert GlamScribeWeb.ClientIP.from_socket(no_info, %{}) == "unknown"
    end

    test "otherwise the connection's own address", %{conn: conn} do
      assert conn |> join("Gus") |> has_element?("#me", "Gus")
      assert RateLimiter.check({:register, "127.0.0.1"}, 1, 3_600_000) != :ok
    end

    test "checking a pasted token is limited per IP too", %{conn: conn} do
      put_config(GlamScribeWeb.Plugs.RateLimit, per_ip_per_minute: 1)
      {:ok, _, token} = Volunteer.register("Hal")
      {:ok, view, _} = live(conn, ~p"/contribute")

      render_hook(view, "restore", %{"token" => "wrong"})
      assert render(view) =~ "That token isn&#39;t valid."

      render_hook(view, "restore", %{"token" => token})
      refute has_element?(view, "#me")
      assert render(view) =~ "Too many attempts; try again in"
      assert render(view) =~ "seconds"
      # the hook tries again by itself once the window has passed
      assert_push_event(view, "retry_restore", %{after_ms: ms})
      assert ms > 0
    end
  end

  # pinned here (sync) because the describe below sets a 60 s interval in
  # the app env, which async tests running meanwhile would also see
  test "with no interval, an event refreshes the summary at once", %{conn: conn} do
    put_config(SummaryCache, interval_ms: 0)
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "worker", %{"type" => "routed", "status" => 201})
    refute :sys.get_state(view.pid).socket.assigns.refresh_scheduled
  end

  describe "the summary is computed at most once per interval" do
    setup do
      put_config(SummaryCache, interval_ms: 60_000)
      :ets.delete(SummaryCache, :summary)

      item =
        Repo.insert!(%Item{
          id: "sum-item",
          label: "Pamphlet",
          manifest_url: "https://example.org/m.json"
        })

      Repo.insert!(%Page{item_id: item.id, canvas_index: 0, image_service: "https://iiif.test/p"})
      Volunteer.offer_item(item.id)
      on_exit(fn -> :ets.delete(SummaryCache, :summary) end)
      :ok
    end

    defp event(n),
      do: %{
        id: n,
        worker: "w#{n}",
        status: "submitted",
        pipeline: "browser-lighton3-1b",
        page_id: n,
        item_id: "sum-item",
        label: "Pamphlet",
        canvas_index: 0,
        image_service: nil,
        chars: 10,
        elapsed_ms: nil,
        at: NaiveDateTime.utc_now()
      }

    test "N viewers and M events: one computation", %{conn: conn} do
      {_, summary_queries} = QueryCounter.count(fn -> Volunteer.summary() end)

      {{v1, v2}, mount_queries} =
        QueryCounter.count(fn ->
          {:ok, v1, _} = live(conn, ~p"/contribute")
          {:ok, v2, _} = live(build_conn(), ~p"/contribute")
          {v1, v2}
        end)

      # one summary for both viewers (and both renders of each)
      assert Enum.count(mount_queries, &summary_query?/1) ==
               Enum.count(summary_queries, &summary_query?/1)

      {_, queries} =
        QueryCounter.count(fn ->
          for n <- 1..5, v <- [v1, v2] do
            send(v.pid, {:contribution, event(n)})
            render_hook(v, "worker", %{"type" => "routed", "status" => 201})
          end

          render(v1) && render(v2)
        end)

      assert queries == []
      assert has_element?(v1, "#activity-5")
      # each viewer scheduled one refresh (the timer's message is sent here
      # by hand), which the cache answers
      assert :sys.get_state(v1.pid).socket.assigns.refresh_scheduled
      for v <- [v1, v2], do: send(v.pid, :refresh_summary)
      {_, queries} = QueryCounter.count(fn -> render(v1) && render(v2) end)
      assert queries == []
      refute :sys.get_state(v1.pid).socket.assigns.refresh_scheduled

      # once the cached value is stale, the first refresh recomputes and the
      # other is served the old value or the new one: one computation
      [{_, value, at}] = :ets.lookup(SummaryCache, :summary)
      :ets.insert(SummaryCache, {:summary, value, at - 120_000})

      {_, queries} =
        QueryCounter.count(fn ->
          for v <- [v1, v2], do: send(v.pid, :refresh_summary)
          render(v1) && render(v2)
        end)

      assert length(queries) == length(summary_queries)
    end
  end

  defp summary_query?(sql), do: sql =~ "contributions" or sql =~ ~s("pages")
end
