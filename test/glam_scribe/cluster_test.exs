defmodule GlamScribe.ClusterTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Cluster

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
