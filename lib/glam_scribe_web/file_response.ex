defmodule GlamScribeWeb.FileResponse do
  @moduledoc """
  Sending a file from disk (`Plug.Conn.send_file/5`): single byte ranges
  (`Range: bytes=...`, honouring `If-Range`), and a send deadline; and
  sending gzipped bytes decompressed (`send_gunzipped/3`).

  Multi-range requests get the whole file (`200`), which RFC 9110 allows.

  ## Send deadline

  A response must be read at an average of at least `:min_bytes_per_s`
  (default 32 KiB/s), with at least `:min_send_ms` (default 60 s) allowed
  (`config :glam_scribe, GlamScribeWeb.FileResponse`); otherwise the request
  process is killed, which closes the connection (and frees its
  `GlamScribeWeb.DownloadLimiter` slot). A client that stops reading
  altogether is also cut off by the socket's `send_timeout` (endpoint
  config). Nothing here holds a database connection either way.
  """
  import Plug.Conn

  @doc """
  Send `path` (`size` bytes) as the response, with `Accept-Ranges` and,
  for a satisfiable single range, a `206` with `Content-Range`. Response
  headers (type, disposition, validators) are the caller's.
  """
  def send(conn, path, size, etag) do
    conn = put_resp_header(conn, "accept-ranges", "bytes")

    case range(conn, size, etag) do
      :full ->
        with_deadline(size, fn -> send_file(conn, 200, path) end)

      {first, last} ->
        len = last - first + 1

        with_deadline(len, fn ->
          conn
          |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
          |> send_file(206, path, first, len)
        end)

      :unsatisfiable ->
        conn
        |> put_resp_header("content-range", "bytes */#{size}")
        |> send_resp(416, "")
    end
  end

  @doc """
  Send gzipped bytes decompressed, as they are read (for a client that
  doesn't accept `Content-Encoding: gzip`): `chunks` is an enumerable of
  the gzipped bytes (a file stream, or an object being fetched from
  storage), consumed as the client reads. Chunked, no byte ranges, under
  the send deadline for its `bytes` uncompressed. Memory stays at a chunk.
  """
  def send_gunzipped(conn, chunks, bytes) do
    z = :zlib.open()
    # windowBits 31: a gzip container
    :ok = :zlib.inflateInit(z, 31)

    try do
      send_chunks(conn, chunks, bytes, &:zlib.inflate(z, &1))
    after
      :zlib.close(z)
    end
  end

  @doc """
  Send `chunks` (an enumerable of binaries, e.g. an object read from
  storage) as they are, chunked, under the same send deadline as
  `send_gunzipped/3`; `bytes` is the size sent, for the deadline. No byte
  ranges. The caller sets the headers (`Content-Encoding: gzip` for
  gzipped bytes sent as `.jsonl`).
  """
  def send_stream(conn, chunks, bytes), do: send_chunks(conn, chunks, bytes, & &1)

  defp send_chunks(conn, chunks, bytes, transform) do
    conn = put_resp_header(conn, "accept-ranges", "none")

    with_deadline(bytes, fn ->
      conn = send_chunked(conn, 200)

      Enum.reduce_while(chunks, conn, fn data, conn ->
        case chunk(conn, transform.(data)) do
          {:ok, conn} -> {:cont, conn}
          # the client went away
          {:error, _} -> {:halt, conn}
        end
      end)
    end)
  end

  @doc """
  Whether the request accepts `Content-Encoding: gzip` (`gzip` or `*`
  listed without `q=0`).

      iex> conn = Plug.Test.conn(:get, "/")
      iex> GlamScribeWeb.FileResponse.gzip_ok?(conn)
      false
      iex> GlamScribeWeb.FileResponse.gzip_ok?(Plug.Conn.put_req_header(conn, "accept-encoding", "br, gzip;q=0.8"))
      true
      iex> GlamScribeWeb.FileResponse.gzip_ok?(Plug.Conn.put_req_header(conn, "accept-encoding", "*, gzip;q=0"))
      false
      iex> GlamScribeWeb.FileResponse.gzip_ok?(Plug.Conn.put_req_header(conn, "accept-encoding", "*"))
      true
  """
  def gzip_ok?(conn) do
    codings =
      for header <- get_req_header(conn, "accept-encoding"),
          part <- String.split(header, ","),
          [name | params] = part |> String.split(";") |> Enum.map(&String.trim/1),
          into: %{} do
        q = Enum.find_value(params, "1", fn p -> with "q=" <> v <- p, do: v, else: (_ -> nil) end)
        {String.downcase(name), not String.match?(q, ~r/^0(\.0*)?$/)}
      end

    Map.get(codings, "gzip", Map.get(codings, "*", false))
  end

  defp range(conn, size, etag) do
    with [spec] <- get_req_header(conn, "range"),
         true <- if_range_ok?(conn, etag) do
      parse_range(spec, size)
    else
      _ -> :full
    end
  end

  # If-Range with our (strong) ETag: the range applies; anything else (an old
  # ETag, or a date: our validators are ETags) means "send it all".
  defp if_range_ok?(conn, etag) do
    case get_req_header(conn, "if-range") do
      [] -> true
      [value | _] -> String.trim(value) == etag
    end
  end

  @doc ~S"""
  Parse a `Range` header against a file of `size` bytes: `{first, last}`
  (inclusive), `:full` (absent, malformed, or several ranges) or
  `:unsatisfiable`.

      iex> GlamScribeWeb.FileResponse.parse_range("bytes=0-99", 1000)
      {0, 99}
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=900-", 1000)
      {900, 999}
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=-100", 1000)
      {900, 999}
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=990-2000", 1000)
      {990, 999}
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=1000-", 1000)
      :unsatisfiable
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=0-1,5-9", 1000)
      :full
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=9-1", 1000)
      :full
      iex> GlamScribeWeb.FileResponse.parse_range("items=0-1", 1000)
      :full
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=-", 1000)
      :full
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=x-y", 1000)
      :full
      iex> GlamScribeWeb.FileResponse.parse_range("bytes=-0", 1000)
      :unsatisfiable
  """
  def parse_range("bytes=" <> spec, size) do
    case String.split(spec, ",") do
      [one] -> one |> String.trim() |> single_range(size)
      _ -> :full
    end
  end

  def parse_range(_, _), do: :full

  defp single_range(spec, size) do
    case Regex.run(~r/^(\d*)-(\d*)$/, spec) do
      [_, "", ""] ->
        :full

      [_, "", n] ->
        n = String.to_integer(n)
        if n == 0 or size == 0, do: :unsatisfiable, else: {max(size - n, 0), size - 1}

      [_, a, b] ->
        first = String.to_integer(a)
        last = if b == "", do: nil, else: String.to_integer(b)

        cond do
          last && last < first -> :full
          first >= size -> :unsatisfiable
          true -> {first, min(last || size - 1, size - 1)}
        end

      nil ->
        :full
    end
  end

  @doc """
  How long sending `bytes` may take, in ms (see the moduledoc).

      iex> GlamScribeWeb.FileResponse.deadline_ms(0)
      60000
      iex> GlamScribeWeb.FileResponse.deadline_ms(32 * 1024 * 600)
      600000
  """
  def deadline_ms(bytes) do
    cfg = Application.get_env(:glam_scribe, __MODULE__, [])
    rate = Keyword.get(cfg, :min_bytes_per_s, 32 * 1024)
    max(Keyword.get(cfg, :min_send_ms, 60_000), div(bytes * 1000, rate))
  end

  defp with_deadline(bytes, fun) do
    {:ok, tref} = :timer.kill_after(deadline_ms(bytes))

    try do
      fun.()
    after
      :timer.cancel(tref)
    end
  end
end
