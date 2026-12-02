defmodule GlamScribeWeb.Plugs.CORS do
  @moduledoc """
  Public, read-only data (downloads and IIIF) is readable from any origin:
  `Access-Control-Allow-Origin: *`, with the caching headers exposed to
  scripts. No credentials are involved, so `*` is safe.

  These routes don't go through the cross-origin isolation pipeline
  (`GlamScribeWeb.Isolation`); that COOP/COEP pair applies only to the
  volunteer page, and a `credentialless` page can still read these
  responses because they're CORS-enabled.
  """
  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    merge_resp_headers(conn, [
      {"access-control-allow-origin", "*"},
      {"access-control-expose-headers",
       "etag, last-modified, content-disposition, content-length, content-range, accept-ranges, retry-after, x-records"}
    ])
  end

  @doc "Answer a CORS preflight (OPTIONS) for these routes."
  def preflight(conn) do
    conn
    |> call([])
    |> put_resp_header("access-control-allow-methods", "GET, HEAD, OPTIONS")
    |> put_resp_header(
      "access-control-allow-headers",
      "if-none-match, if-modified-since, if-range, range, accept"
    )
    |> put_resp_header("access-control-max-age", "86400")
    |> send_resp(204, "")
  end
end
