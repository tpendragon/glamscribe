defmodule GlamScribe.S3Stub do
  @moduledoc """
  A fake S3 bucket behind `GlamScribe.HTTPStub`, for
  `GlamScribe.ExportStore.S3`: objects kept in an Agent, every request
  recorded (method, path, headers, body size).

      store = GlamScribe.S3Stub.start()        # in a test: also puts :export_store
      GlamScribe.S3Stub.objects(store)         # %{"exports/<key>" => bytes}
      GlamScribe.S3Stub.requests(store)        # oldest first

  `fail: %{method => status}` answers that method with an error status;
  `on_put: fun` runs (in the requesting process) before a PUT is stored.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @config [
    bucket: "downloads",
    endpoint: "https://storage.example",
    region: "auto",
    access_key_id: "AKIDEXAMPLE",
    secret_access_key: "not-a-real-secret"
  ]

  def config, do: @config

  def start(opts \\ []) do
    agent =
      start_supervised!(
        Supervisor.child_spec({Agent, fn -> %{objects: %{}, requests: []} end},
          id: make_ref()
        )
      )

    GlamScribe.TestEnv.put_env(:export_store, {GlamScribe.ExportStore.S3, @config})
    GlamScribe.HTTPStub.stub(&handle(&1, agent, opts))
    agent
  end

  def objects(agent), do: Agent.get(agent, & &1.objects)
  def requests(agent), do: agent |> Agent.get(& &1.requests) |> Enum.reverse()

  def put_object(agent, key, data),
    do: Agent.update(agent, &put_in(&1, [:objects, "exports/" <> key], data))

  defp handle(conn, agent, opts) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
    "/downloads/" <> object = conn.request_path

    Agent.update(agent, fn s ->
      request = %{
        method: conn.method,
        path: conn.request_path,
        query: conn.query_string,
        headers: Map.new(conn.req_headers),
        body: body
      }

      %{s | requests: [request | s.requests]}
    end)

    case opts |> Keyword.get(:fail, %{}) |> Map.get(conn.method) do
      nil -> respond(conn, agent, object, body, opts)
      status -> Plug.Conn.send_resp(conn, status, "<Error><Code>Stubbed</Code></Error>")
    end
  end

  defp respond(%{method: "PUT"} = conn, agent, object, body, opts) do
    if fun = opts[:on_put], do: fun.()
    Agent.update(agent, &put_in(&1, [:objects, object], body))
    Plug.Conn.send_resp(conn, 200, "")
  end

  defp respond(%{method: "GET"} = conn, agent, object, _body, _opts) do
    case Map.fetch(objects(agent), object) do
      {:ok, data} ->
        # in pieces, as a real response arrives
        conn = Plug.Conn.send_chunked(conn, 200)

        data
        |> chunks()
        |> Enum.reduce(conn, fn piece, conn ->
          {:ok, conn} = Plug.Conn.chunk(conn, piece)
          conn
        end)

      :error ->
        Plug.Conn.send_resp(conn, 404, "<Error><Code>NoSuchKey</Code></Error>")
    end
  end

  defp respond(%{method: "DELETE"} = conn, agent, object, _body, _opts) do
    Agent.update(agent, &update_in(&1, [:objects], fn o -> Map.delete(o, object) end))
    Plug.Conn.send_resp(conn, 204, "")
  end

  defp chunks(<<piece::binary-size(100), rest::binary>>), do: [piece | chunks(rest)]
  defp chunks(rest), do: [rest]
end
