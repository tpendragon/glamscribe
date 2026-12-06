defmodule GlamScribeWeb.Plugs.RateLimit do
  @moduledoc """
  Request limits for `/api/v1` (`GlamScribe.RateLimiter`, one-minute
  windows):

    * `plug RateLimit, :ip` — per client IP (`GlamScribeWeb.ClientIP`),
      before token auth, so floods with bad tokens never reach the database;
    * `plug RateLimit, :token` — per worker account (after
      `GlamScribeWeb.Plugs.WorkerAuth`, which assigns `:worker`);
    * `plug RateLimit, :search` — IIIF Content Search, per client IP, a
      limit of its own (`:search_per_ip_per_minute`, default 120): each
      search reads an item's text.

  Over a limit the answer is `429 {"error": "rate_limited", "retry_after":
  s}` with a `Retry-After` header (seconds).

  Config (`config :glam_scribe, GlamScribeWeb.Plugs.RateLimit`):
  `:per_ip_per_minute` (default 600: a classroom behind one NAT is many
  browsers) and `:per_token_per_minute` (default 240).
  """
  import Plug.Conn

  alias GlamScribe.RateLimiter

  @minute 60_000

  def init(by) when by in [:ip, :token, :search], do: by

  def call(conn, :ip), do: respond(conn, check_ip(GlamScribeWeb.ClientIP.get(conn)))

  def call(conn, :search), do: respond(conn, check_search(GlamScribeWeb.ClientIP.get(conn)))

  def call(%{assigns: %{worker: worker}} = conn, :token),
    do: respond(conn, hit({:api_token, worker}, setting(:per_token_per_minute, 240)))

  @doc """
  Count a request from `ip` against the per-IP limit (also used for
  LiveView events that query the database for anyone): `:ok` or
  `{:error, retry_after_seconds}`.
  """
  def check_ip(ip), do: hit({:api_ip, bucket(ip)}, setting(:per_ip_per_minute, 600))

  @doc "Count a search from `ip` (the IIIF endpoints and the item page share it)."
  def check_search(ip),
    do: hit({:search_ip, bucket(ip)}, setting(:search_per_ip_per_minute, 120))

  @doc """
  The address a limit counts against: an IPv6 address's /64 (one
  customer's network, whose addresses are theirs to rotate through), any
  other address as it is.

      iex> GlamScribeWeb.Plugs.RateLimit.bucket("2001:db8:1:2:aaaa:bbbb:cccc:dddd")
      "2001:db8:1:2::/64"
      iex> GlamScribeWeb.Plugs.RateLimit.bucket("192.0.2.7")
      "192.0.2.7"
  """
  def bucket(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, {a, b, c, d, _, _, _, _}} -> "#{:inet.ntoa({a, b, c, d, 0, 0, 0, 0})}/64"
      _ -> ip
    end
  end

  def bucket(ip), do: ip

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
