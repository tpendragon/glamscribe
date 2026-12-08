defmodule GlamScribeWeb.FileResponseGunzipTest do
  @moduledoc "Sending gzipped bytes decompressed (`FileResponse.send_gunzipped/3`), from a file stream."
  use ExUnit.Case, async: true

  alias GlamScribeWeb.FileResponse

  # A connection whose client goes away after `ok` chunks.
  defmodule ClosingAdapter do
    def send_chunked(state, _status, _headers), do: {:ok, nil, state}

    def chunk(%{ok: 0} = state, _body) do
      send(state.test, :closed)
      {:error, :closed}
    end

    def chunk(state, body) do
      send(state.test, {:chunk, body})
      {:ok, nil, %{state | ok: state.ok - 1}}
    end
  end

  setup do
    path = Path.join(System.tmp_dir!(), "gunzip_#{System.unique_integer([:positive])}.gz")
    # several 64 KiB reads' worth of incompressible data
    data = :crypto.strong_rand_bytes(300_000)
    File.write!(path, :zlib.gzip(data))
    on_exit(fn -> File.rm(path) end)
    %{path: path, data: data}
  end

  defp chunks(path), do: File.stream!(path, 64 * 1024)

  test "decompressed in chunks, all of it", %{path: path, data: data} do
    conn = FileResponse.send_gunzipped(Plug.Test.conn(:get, "/"), chunks(path), byte_size(data))
    assert conn.state == :chunked
    assert conn.resp_body == data
    assert Plug.Conn.get_resp_header(conn, "accept-ranges") == ["none"]
  end

  test "stops when the client goes away", %{path: path, data: data} do
    conn = %{Plug.Test.conn(:get, "/") | adapter: {ClosingAdapter, %{test: self(), ok: 1}}}
    FileResponse.send_gunzipped(conn, chunks(path), byte_size(data))
    assert_received {:chunk, _}
    assert_received :closed
    refute_received {:chunk, _}
  end
end
