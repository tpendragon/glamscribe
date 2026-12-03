defmodule GlamScribe.ClusterTest do
  # app env and OS env: not async
  use ExUnit.Case, async: false

  alias GlamScribe.{Cluster, TestEnv}

  test "the machine id comes from Fly's FLY_MACHINE_ID (app env overrides)" do
    TestEnv.delete_env(:machine_id)
    prev = System.get_env("FLY_MACHINE_ID")

    on_exit(fn ->
      if prev,
        do: System.put_env("FLY_MACHINE_ID", prev),
        else: System.delete_env("FLY_MACHINE_ID")
    end)

    System.delete_env("FLY_MACHINE_ID")
    assert Cluster.machine_id() == nil
    System.put_env("FLY_MACHINE_ID", "d89343eb525448")
    assert Cluster.machine_id() == "d89343eb525448"
    TestEnv.put_env(:machine_id, "override")
    assert Cluster.machine_id() == "override"
  end

  test "a node is alive when it's this one or connected" do
    assert Cluster.alive?(to_string(node()))
    refute Cluster.alive?("glamscribe-x@fdaa::1")
    refute Cluster.alive?(nil)
  end

  test "on_others reaches every other node (none in tests)" do
    assert Cluster.on_others(Kernel, :node, []) == []
  end

  test "the release names Fly machines as cluster nodes" do
    env = File.read!(Path.expand("../../rel/env.sh.eex", __DIR__))
    assert env =~ ~s|export DNS_CLUSTER_QUERY="${FLY_APP_NAME}.internal"|
    assert env =~ ~s|export RELEASE_DISTRIBUTION="name"|
    assert env =~ ~s|export RELEASE_NODE="${FLY_APP_NAME}-${FLY_IMAGE_REF##*-}@${FLY_PRIVATE_IP}"|
    assert env =~ ~s|export ERL_AFLAGS="-proto_dist inet6_tcp"|
  end
end
