defmodule GlamScribeWeb.Plugs.RateLimit do
  @moduledoc """
  Request limits for `/api/v1` (`GlamScribe.RateLimiter`, one-minute
  windows):

    * `plug RateLimit, :ip` — per client IP (`GlamScribeWeb.ClientIP`),
      before token auth, so floods with bad tokens never reach the database;
    * `plug RateLimit, :token` — per worker account (after
      `GlamScribeWeb.Plugs.WorkerAuth`, which assigns `:worker`).

  Over a limit the answer is `429 {"error": "rate_limited", "retry_after":
  s}` with a `Retry-After` header (seconds).

  Config (`config :glam_scribe, GlamScribeWeb.Plugs.RateLimit`):
  `:per_ip_per_minute` (default 600: a classroom behind one NAT is many
  browsers) and `:per_token_per_minute` (default 240).
  """
  import Plug.Conn

  alias GlamScribe.RateLimiter

  @minute 60_000

  def init(by) when by in [:ip, :token], do: by

  def call(conn, :ip), do: respond(conn, check_ip(GlamScribeWeb.ClientIP.get(conn)))

  def call(%{assigns: %{worker: worker}} = conn, :token),
    do: respond(conn, hit({:api_token, worker}, setting(:per_token_per_minute, 240)))

  @doc """
  Count a request from `ip` against the per-IP limit (also used for
  LiveView events that query the database for anyone): `:ok` or
  `{:error, retry_after_seconds}`.
  """
  def check_ip(ip), do: hit({:api_ip, ip}, setting(:per_ip_per_minute, 600))

  defp setting(key, default),
    do: Application.get_env(:glam_scribe, __MODULE__, []) |> Keyword.get(key, default)

  defp hit(key, limit) do
    case RateLimiter.hit(key, limit, @minute) do
      :ok -> :ok
      {:error, ms} -> {:error, RateLimiter.retry_after_seconds(ms)}
    end
  end

  defp respond(conn, :ok), do: conn
  defp respond(conn, {:error, secs}), do: conn |> too_many(secs) |> halt()

  @doc "Send the 429 (with `Retry-After: secs`)."
  def too_many(conn, secs) do
    conn
    |> put_resp_header("retry-after", to_string(secs))
    |> put_resp_content_type("application/json")
    |> send_resp(429, Jason.encode!(%{error: "rate_limited", retry_after: secs}))
  end
end
