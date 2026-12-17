defmodule GlamScribe.Cluster do
  @moduledoc """
  This machine among the app's machines. On Fly each machine is an Erlang
  node named by `GlamScribe.Distribution`, joined to the others by `DNSCluster`
  (`DNS_CLUSTER_QUERY`), so PubSub reaches every LiveView.
  """

  @doc "Run `fun` (module, function, args) on every other connected node."
  def on_others(m, f, a), do: :erpc.multicall(Node.list(), m, f, a, 5_000)
end
