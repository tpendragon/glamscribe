defmodule GlamScribe.HostThrottleTest do
  @moduledoc "One manifest request a second per host, across nodes (`GlamScribe.HostThrottle`)."
  # concurrent reservations from tasks share the sandbox; app env: not async
  use GlamScribe.DataCase, async: false

  alias GlamScribe.{HostThrottle, HTTPStub, IIIF, TestEnv}

  test "callers queue a second apart per host; other hosts don't wait" do
    assert HostThrottle.reserve("figgy.example.org", 1000) == 0
    assert_in_delta HostThrottle.reserve("figgy.example.org", 1000), 1000, 50
    assert_in_delta HostThrottle.reserve("figgy.example.org", 1000), 2000, 50
    assert HostThrottle.reserve("other.example.org", 1000) == 0
  end

  test "concurrent callers each get their own slot" do
    waits =
      1..5
      |> Task.async_stream(fn _ -> HostThrottle.reserve("busy.example.org", 1000) end)
      |> Enum.map(fn {:ok, w} -> w end)
      |> Enum.sort()

    for {w, i} <- Enum.with_index(waits), do: assert_in_delta(w, i * 1000, 100)
  end

  test "a host whose slot has passed goes straight away" do
    Repo.query!(
      "INSERT INTO host_throttle (host, next_at) VALUES ('idle.example.org', now() - interval '1 hour')"
    )

    assert HostThrottle.reserve("idle.example.org", 1000) == 0
  end

  test "the interval: 1 s by default, configurable per host, 0 unthrottled" do
    TestEnv.put_env(GlamScribe.HostThrottle, [])
    assert HostThrottle.interval_ms("any.example.org") == 1000

    TestEnv.put_env(GlamScribe.HostThrottle,
      interval_ms: 500,
      hosts: %{"slow.example.org" => 5000, "fast.example.org" => 0}
    )

    assert HostThrottle.interval_ms("any.example.org") == 500
    assert HostThrottle.interval_ms("slow.example.org") == 5000
    assert HostThrottle.reserve("fast.example.org") == 0
    assert Repo.query!("SELECT count(*) FROM host_throttle").rows == [[0]]
    assert HostThrottle.wait("not a url") == :ok
  end

  test "manifest fetches take a slot and say who's asking" do
    TestEnv.put_env(GlamScribe.HostThrottle, interval_ms: 1000)
    test = self()

    HTTPStub.stub(fn conn ->
      send(test, {:ua, Plug.Conn.get_req_header(conn, "user-agent")})
      Req.Test.json(conn, %{"items" => []})
    end)

    assert {:ok, _} = IIIF.fetch_document("https://iiif.example.org/m.json")
    assert_received {:ua, [ua]}
    assert ua == GlamScribe.HTTP.user_agent() and ua =~ "glamscribe.com"

    # the next request to that host would wait its second
    assert_in_delta HostThrottle.reserve("iiif.example.org"), 1000, 100
  end
end
