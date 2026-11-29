defmodule OcrRunner.HTTPStub do
  @moduledoc """
  Every Req request the app makes goes through `OcrRunner.HTTP`, which in
  tests carries `plug: {Req.Test, OcrRunner.HTTPStub}` (config/test.exs), so
  tests never touch the network or the local model servers.

  Stubs belong to the test process and the processes it starts (`$callers`),
  so modules using this can be `async: true`; a process started elsewhere
  needs `Req.Test.allow(OcrRunner.HTTPStub, self(), pid)`.

      use OcrRunner.HTTPStub

      test "...", do: OcrRunner.HTTPStub.stub(fn conn -> Req.Test.json(conn, %{}) end)
  """

  defmacro __using__(_opts) do
    quote do
      setup do
        OcrRunner.HTTPStub.install()
      end
    end
  end

  @doc "Install the default stub: anything unexpected is a 599, so it fails loudly."
  def install do
    stub(fn conn -> Plug.Conn.send_resp(conn, 599, "unstubbed #{conn.request_path}") end)
    :ok
  end

  def stub(fun), do: Req.Test.stub(__MODULE__, fun)

  @doc "Read and JSON-decode the request body."
  def json_body(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
    {Jason.decode!(body), conn}
  end
end
