defmodule GlamScribe.Cluster do
  @moduledoc """
  This machine among the app's machines. On Fly each machine is an Erlang
  node named in `rel/env.sh.eex`, joined to the others by `DNSCluster`
  (`DNS_CLUSTER_QUERY`), so PubSub reaches every LiveView; `FLY_MACHINE_ID`
  names the machine for the Fly proxy (`fly-replay`).
  """

  @doc "This machine's id (`FLY_MACHINE_ID`), or nil off Fly."
  def machine_id,
    do: Application.get_env(:glam_scribe, :machine_id) || System.get_env("FLY_MACHINE_ID")

  @doc "Whether the node named `name` is this one or connected to it."
  def alive?(nil), do: false

  def alive?(name) when is_binary(name),
    do: Enum.any?([node() | Node.list()], &(Atom.to_string(&1) == name))

  @doc "Run `fun` (module, function, args) on every other connected node."
  def on_others(m, f, a), do: :erpc.multicall(Node.list(), m, f, a, 5_000)
end
