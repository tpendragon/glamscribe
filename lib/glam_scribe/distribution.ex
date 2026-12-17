defmodule GlamScribe.Distribution do
  @moduledoc """
  Makes each Fly machine an Erlang node, so `DNSCluster` (`DNS_CLUSTER_QUERY`,
  `<app>.internal` on Fly) joins the machines and PubSub reaches every
  LiveView. Off Fly (no `FLY_APP_NAME`) the node stays undistributed.

  The image is distroless: no shell, so no release start script or
  `rel/env.sh` to name the node. The application starts distribution itself,
  named `<app>-<image ref suffix>@<private IP>`, with a cookie derived from
  `SECRET_KEY_BASE` and the image ref (`RELEASE_COOKIE` overrides it): machines
  running one image cluster, a rolling deploy's old and new ones don't.

  erlexec can only start epmd through `/bin/sh`, so nodes run without it:
  fly.toml's `ERL_AFLAGS` (`-proto_dist inet6_tcp -start_epmd false
  -erl_epmd_port 4370`) has every node listen on, and dial, port 4370.

  For a remote console, the node writes the arguments of one to
  `$RELEASE_TMP/remsh.args` (`remsh_args/1`); see docs/deploy.md.
  """

  @doc """
  The node name and cookie of this machine, from its environment, or nil when
  it isn't a Fly machine.
  """
  def config(env) do
    with app when is_binary(app) <- env["FLY_APP_NAME"],
         ip when is_binary(ip) <- env["FLY_PRIVATE_IP"],
         image when is_binary(image) <- env["FLY_IMAGE_REF"] do
      suffix = image |> String.split("-") |> List.last()

      cookie =
        env["RELEASE_COOKIE"] ||
          :crypto.hash(:sha256, ["erlang cookie\n", Map.fetch!(env, "SECRET_KEY_BASE"), image])
          |> Base.encode32(padding: false)

      %{node: :"#{app}-#{suffix}@#{ip}", cookie: String.to_atom(cookie), ip: ip}
    else
      _ -> nil
    end
  end

  @doc """
  Starts distribution as `config/1` says and writes the remote console's
  arguments to `dir`; `:ignore` off Fly or when the node is already
  distributed. `start_node` is `:net_kernel.start/2` (a stand-in in tests).
  """
  def start,
    do: start(System.get_env(), System.get_env("RELEASE_TMP", "/tmp"), &:net_kernel.start/2)

  def start(env, dir, start_node) do
    case config(env) do
      %{} = config when node() == :nonode@nohost ->
        {:ok, _} = start_node.(config.node, %{name_domain: :longnames})
        # (the cookie can only be set once distribution is up)
        if Node.alive?(), do: true = :erlang.set_cookie(config.cookie)

        path = Path.join(dir, "remsh.args")
        File.write!(path, remsh_args(config))
        File.chmod!(path, 0o600)
        :ok

      _ ->
        :ignore
    end
  end

  @doc """
  An args file for a hidden, non-listening console node that attaches IEx to
  this one: `erlexec -noshell -user elixir -boot .../start_clean -boot_var
  RELEASE_LIB /app/lib -args_file <it>`.
  """
  def remsh_args(%{node: node, cookie: cookie, ip: ip}) do
    "-setcookie #{cookie} -hidden -name console@#{ip} -dist_listen false " <>
      "-extra --no-halt +iex --remsh #{node}\n"
  end
end
