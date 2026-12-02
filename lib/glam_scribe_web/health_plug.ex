defmodule GlamScribeWeb.HealthPlug do
  @moduledoc """
  `GET /health` for load balancers and container health checks (fly.io):
  200 "ok" when the database answers, 503 otherwise. Mounted in the endpoint
  before sessions and the router, and excluded from `force_ssl`, so plain
  HTTP checks on the internal port aren't redirected.
  """

  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: method, path_info: ["health"]} = conn, opts)
      when method in ["GET", "HEAD"] do
    check = Keyword.get(opts, :check, &db_ok?/0)
    {status, body} = if check.(), do: {200, "ok"}, else: {503, "database unavailable"}

    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, body)
    |> halt()
  end

  def call(conn, _opts), do: conn

  @doc false
  def db_ok?(repo \\ GlamScribe.Repo) do
    match?({:ok, _}, Ecto.Adapters.SQL.query(repo, "SELECT 1", []))
  catch
    # raised errors (repo not running) and exits (pool down) alike
    _kind, _reason -> false
  end
end
