defmodule GlamScribeWeb.BackgroundTabTest do
  @moduledoc """
  A volunteer leaves /contribute running in a background tab. Browsers
  throttle its timers, so the LiveView connection drops; these guard the
  settings that keep that from reloading the page (which kills the worker).
  """
  use ExUnit.Case, async: true

  test "the server waits out a throttled tab's late heartbeats" do
    {_, _, opts} =
      Enum.find(GlamScribeWeb.Endpoint.__sockets__(), fn {path, _, _} -> path == "/live" end)

    assert opts[:websocket][:timeout] >= 120_000
  end

  test "the client reconnects in a hidden tab" do
    assert File.read!(Path.expand("../../assets/js/app.js", __DIR__)) =~
             ~r/reconnectWhenHidden:\s*true/
  end

  test "the volunteer hook only sends worker progress while connected" do
    src = File.read!(Path.expand("../../lib/glam_scribe_web/live/contribute_live.ex", __DIR__))
    refute src =~ ~s(this.pushEvent("worker")
    assert src =~ ~r/send\(event, payload\) \{\s*if \(this\.liveSocket\.isConnected\(\)\)/
  end

  test "a worker that fails to load is started again, and Stop cancels that" do
    src = File.read!(Path.expand("../../lib/glam_scribe_web/live/contribute_live.ex", __DIR__))
    refute src =~ ~s(this.worker.onerror = (e\) => this.send("worker", { type: "error")
    assert src =~ ~r/this\.retrySpawn = setTimeout\(\(\) => this\.spawn\(cfg\), 30_000\)/
    assert src =~ ~r/stop\(\) \{ clearTimeout\(this\.retrySpawn\)/
  end

  # behaviour: browser_worker/test/contribute_hook.test.mjs
  test "only one tab in a browser reads; another waits for its lock" do
    src = File.read!(Path.expand("../../lib/glam_scribe_web/live/contribute_live.ex", __DIR__))
    assert src =~ ~s(const LOCK = "glamscribe-volunteer-worker")
    assert src =~ ~s[navigator.locks.request(LOCK, { ifAvailable: true }]
    assert src =~ ~s[navigator.locks.request(LOCK, { signal: ac.signal }]
    # Stop and closing the tab let the lock go; a worker restart keeps it
    assert src =~ ~s[this.handleEvent("stop", () => { writeRun(null); this.endRun() })]
    assert src =~ ~s[destroyed() { clearTimeout(this.retry); this.endRun() }]
  end
end
