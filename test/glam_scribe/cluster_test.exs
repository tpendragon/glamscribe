defmodule GlamScribe.ClusterTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Cluster

  test "on_others reaches every other node (none in tests)" do
    assert Cluster.on_others(Kernel, :node, []) == []
  end

  test "Fly machines reach each other over IPv6 without epmd" do
    fly = File.read!(Path.expand("../../fly.toml", __DIR__))
    assert fly =~ ~s|ERL_AFLAGS = "-proto_dist inet6_tcp -start_epmd false -erl_epmd_port 4370"|
  end
end
