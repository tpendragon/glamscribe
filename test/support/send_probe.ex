defmodule GlamScribeWeb.SendProbe do
  @moduledoc """
  A `Plug.Conn` adapter for tests that wraps Plug's test adapter and, at
  every moment the response is written (`send_resp`, `send_file`,
  `send_chunked`, each `chunk`), reports to the test process whether the
  writing process holds a database connection: checked out
  (`Repo.checked_out?/0`) or inside a transaction (`Repo.in_transaction?/0`).

  A real client reads the response while those writes block, so a write
  made while holding a connection holds it for as long as the client takes.

      conn = SendProbe.get(GlamScribeWeb.Endpoint, path)
      assert_received {:send_probe, :send_file, %{checked_out: false, in_transaction: false}}
  """
  @behaviour Plug.Conn.Adapter

  alias Plug.Adapters.Test.Conn, as: TestConn

  @doc "Wrap `conn`'s (test) adapter; reports go to the calling process."
  def attach(%Plug.Conn{adapter: {TestConn, state}} = conn),
    do: %{conn | adapter: {__MODULE__, {state, self()}}}

  @doc """
  GET `path` through `endpoint` with the probe attached (Phoenix.ConnTest's
  `get/2` builds its own adapter, so it can't be used here).
  """
  def get(endpoint, path) do
    Phoenix.ConnTest.build_conn()
    |> TestConn.conn(:get, path, nil)
    |> attach()
    |> endpoint.call(endpoint.init([]))
  end

  defp probe({_state, test}, event) do
    send(
      test,
      {:send_probe, event,
       %{
         checked_out: GlamScribe.Repo.checked_out?(),
         in_transaction: GlamScribe.Repo.in_transaction?()
       }}
    )
  end

  defp wrap({:ok, body, state}, {_, test}), do: {:ok, body, {state, test}}
  defp wrap({:ok, state}, {_, test}), do: {:ok, {state, test}}
  defp wrap(other, _), do: other

  @impl true
  def send_resp({state, _} = p, status, headers, body) do
    probe(p, :send_resp)
    wrap(TestConn.send_resp(state, status, headers, body), p)
  end

  @impl true
  def send_file({state, _} = p, status, headers, path, offset, length) do
    probe(p, :send_file)
    wrap(TestConn.send_file(state, status, headers, path, offset, length), p)
  end

  @impl true
  def send_chunked({state, _} = p, status, headers) do
    probe(p, :send_chunked)
    wrap(TestConn.send_chunked(state, status, headers), p)
  end

  @impl true
  def chunk({state, _} = p, body) do
    probe(p, :chunk)
    wrap(TestConn.chunk(state, body), p)
  end

  @impl true
  def read_req_body({state, _} = p, opts) do
    case TestConn.read_req_body(state, opts) do
      {tag, data, state} -> {tag, data, {state, elem(p, 1)}}
      other -> other
    end
  end

  @impl true
  def inform({state, _}, status, headers), do: TestConn.inform(state, status, headers)

  @impl true
  def upgrade({state, _} = p, protocol, opts),
    do: wrap(TestConn.upgrade(state, protocol, opts), p)

  @impl true
  def push({state, _}, path, headers), do: TestConn.push(state, path, headers)

  @impl true
  def get_peer_data({state, _}), do: TestConn.get_peer_data(state)

  @impl true
  def get_sock_data({state, _}), do: TestConn.get_sock_data(state)

  @impl true
  def get_ssl_data({state, _}), do: TestConn.get_ssl_data(state)

  @impl true
  def get_http_protocol({state, _}), do: TestConn.get_http_protocol(state)
end
