defmodule OcrRunner.HTTPStub do
  @moduledoc """
  Routes every Req request made by the app to a `Req.Test` stub, so tests
  never touch the network or the local model servers.

  The app's HTTP calls hardcode their Req options, so the only injection
  point is Req's global `default_options`. Modules using this must run with
  `async: false`.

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

  @doc "Install the stub plug and a throwaway image cache dir; restores both on exit."
  def install do
    prev_req = Application.get_env(:req, :default_options)
    prev_cache = Application.get_env(:ocr_runner, :image_cache)

    cache =
      Path.join(System.tmp_dir!(), "ocr_runner_test_cache_#{System.unique_integer([:positive])}")

    Req.default_options(plug: {Req.Test, __MODULE__})
    Application.put_env(:ocr_runner, :image_cache, cache)

    # default: anything unexpected is a 599 so it fails loudly
    stub(fn conn -> Plug.Conn.send_resp(conn, 599, "unstubbed #{conn.request_path}") end)

    ExUnit.Callbacks.on_exit(fn ->
      if prev_req,
        do: Application.put_env(:req, :default_options, prev_req),
        else: Application.delete_env(:req, :default_options)

      Application.put_env(:ocr_runner, :image_cache, prev_cache)
      File.rm_rf(cache)
    end)

    {:ok, cache_dir: cache}
  end

  def stub(fun), do: Req.Test.stub(__MODULE__, fun)

  @doc "Read and JSON-decode the request body."
  def json_body(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
    {Jason.decode!(body), conn}
  end
end
