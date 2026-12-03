defmodule GlamScribe.TestConfigTest do
  # Evaluates config/test.exs with LIVE_HTTP set and unset: not async.
  use ExUnit.Case, async: false

  @test_config Path.expand("../../config/test.exs", __DIR__)

  defp req_options(live) do
    old = System.get_env("LIVE_HTTP")

    try do
      if live, do: System.put_env("LIVE_HTTP", live), else: System.delete_env("LIVE_HTTP")
      Config.Reader.read!(@test_config, env: :test)[:glam_scribe][:req_options]
    after
      if old, do: System.put_env("LIVE_HTTP", old), else: System.delete_env("LIVE_HTTP")
    end
  end

  test "tests send every request to the Req.Test stub" do
    assert req_options(nil) == [plug: {Req.Test, GlamScribe.HTTPStub}, retry: false]
    assert req_options("0") == req_options(nil)
  end

  test "LIVE_HTTP=1 reaches the network, for CI's model and image fetch steps" do
    assert req_options("1") == []

    ci = File.read!(Path.expand("../../.github/workflows/ci.yml", __DIR__))

    for step <- ["Fetch page models", "Fetch eval images"] do
      assert ci =~ ~r/- name: #{step}[^\n]*\n\s+env: \{ LIVE_HTTP: "1" \}\n/,
             "CI's #{step} step runs against the stub"
    end
  end
end
