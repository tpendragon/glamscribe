defmodule OcrRunnerWeb.ClosedConnAdapter do
  @moduledoc """
  A minimal `Plug.Conn` adapter whose client has gone away: chunked
  responses start, but every chunk fails with `{:error, :closed}`. Each
  attempted chunk is reported to `owner` as `{:chunk_attempt, data}`.
  """

  def conn(owner) do
    %{Plug.Test.conn(:get, "/") | adapter: {__MODULE__, owner}}
  end

  def send_chunked(owner, _status, _headers), do: {:ok, nil, owner}

  def chunk(owner, data) do
    send(owner, {:chunk_attempt, IO.iodata_to_binary(data)})
    {:error, :closed}
  end
end
