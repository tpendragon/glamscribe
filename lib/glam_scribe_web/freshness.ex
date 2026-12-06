defmodule GlamScribeWeb.Freshness do
  @moduledoc """
  Conditional GET for the per-item download and IIIF endpoints: a strong
  `ETag` (from a SHA-256 of the body) and `Last-Modified` (the newest of the
  item and its finished pages), answering `304 Not Modified` when the
  client's `If-None-Match` matches, or — without `If-None-Match` — when
  `If-Modified-Since` is not older than `Last-Modified`.
  """
  import Plug.Conn

  @doc "Send `body` with caching headers, or a 304 if the client has it."
  def send_fresh(conn, body, %NaiveDateTime{} = last_modified) do
    etag = etag(body)
    last_modified = NaiveDateTime.truncate(last_modified, :second)

    conn = put_validators(conn, etag, last_modified, "public, max-age=60")

    if not_modified?(conn, etag, last_modified),
      do: send_resp(conn, 304, ""),
      else: send_resp(conn, 200, body)
  end

  @doc """
  Send `body` with only a strong `ETag` and `Cache-Control`, or a 304 if
  the client's `If-None-Match` matches: for answers that have no
  modification time, such as "nothing here yet".
  """
  def send_etagged(conn, body, cache_control \\ "public, max-age=60") do
    etag = etag(body)

    conn =
      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", cache_control)

    if etag_matches?(conn, etag),
      do: send_resp(conn, 304, ""),
      else: send_resp(conn, 200, body)
  end

  defp etag(body) do
    digest = :crypto.hash(:sha256, body) |> Base.url_encode64(padding: false)
    ~s("#{binary_part(digest, 0, 27)}")
  end

  @doc "Whether the client's `If-None-Match` names `etag` (also weakly, or `*`)."
  def etag_matches?(conn, etag) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.any?(&(&1 in ["*", etag, "W/" <> etag]))
  end

  @doc "Set `ETag`, `Last-Modified` (truncated to seconds) and `Cache-Control`."
  def put_validators(conn, etag, %NaiveDateTime{} = last_modified, cache_control) do
    conn
    |> put_resp_header("etag", etag)
    |> put_resp_header("last-modified", http_date(NaiveDateTime.truncate(last_modified, :second)))
    |> put_resp_header("cache-control", cache_control)
  end

  @doc """
  Whether the client already has this version: `If-None-Match` matches
  `etag` (also weakly, or `*`), or — only without `If-None-Match` —
  `If-Modified-Since` is not older than `last_modified`.
  """
  def not_modified?(conn, etag, %NaiveDateTime{} = last_modified) do
    last_modified = NaiveDateTime.truncate(last_modified, :second)

    case get_req_header(conn, "if-none-match") do
      [_ | _] ->
        etag_matches?(conn, etag)

      [] ->
        with [since | _] <- get_req_header(conn, "if-modified-since"),
             {:ok, t} <- parse_http_date(since) do
          NaiveDateTime.compare(last_modified, t) != :gt
        else
          _ -> false
        end
    end
  end

  @doc ~S"""
      iex> GlamScribeWeb.Freshness.http_date(~N[2026-11-28 09:05:03])
      "Sat, 28 Nov 2026 09:05:03 GMT"
  """
  def http_date(%NaiveDateTime{} = t), do: Calendar.strftime(t, "%a, %d %b %Y %H:%M:%S GMT")

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc ~S"""
  Parse an IMF-fixdate (RFC 9110), the format servers send back.

      iex> GlamScribeWeb.Freshness.parse_http_date("Sat, 28 Nov 2026 09:05:03 GMT")
      {:ok, ~N[2026-11-28 09:05:03]}

      iex> GlamScribeWeb.Freshness.parse_http_date("yesterday")
      :error
  """
  def parse_http_date(s) do
    re = ~r/^\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$/

    with [_, d, mon, y, hh, mm, ss] <- Regex.run(re, String.trim(s)),
         m when is_integer(m) <- Enum.find_index(@months, &(&1 == mon)),
         [d, y, hh, mm, ss] = Enum.map([d, y, hh, mm, ss], &String.to_integer/1),
         {:ok, t} <- NaiveDateTime.new(y, m + 1, d, hh, mm, ss) do
      {:ok, t}
    else
      _ -> :error
    end
  end
end
