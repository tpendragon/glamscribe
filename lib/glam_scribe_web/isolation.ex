defmodule GlamScribeWeb.Isolation do
  @moduledoc """
  Cross-origin isolation headers for the volunteer page and the browser
  worker's files: with them, `crossOriginIsolated` is true and
  onnxruntime-web can use SharedArrayBuffer for multi-threaded WASM.

  COEP is `credentialless` rather than `require-corp` so cross-origin IIIF
  images (which don't send Cross-Origin-Resource-Policy) still load.
  """

  @headers %{
    "cross-origin-opener-policy" => "same-origin",
    "cross-origin-embedder-policy" => "credentialless"
  }

  def headers, do: @headers

  def put_headers(conn), do: Plug.Conn.merge_resp_headers(conn, @headers)
end
