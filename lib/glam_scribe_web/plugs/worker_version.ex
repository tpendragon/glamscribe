defmodule GlamScribeWeb.Plugs.WorkerVersion do
  @moduledoc """
  Says which version of the volunteer worker the site serves
  (`x-worker-version`, `GlamScribeWeb.WorkerVersion`) on volunteer API
  responses, so a worker loaded before a deploy knows to restart.
  """
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case GlamScribeWeb.WorkerVersion.current() do
      nil -> conn
      v -> Plug.Conn.put_resp_header(conn, "x-worker-version", v)
    end
  end
end
