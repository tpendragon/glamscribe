defmodule GlamScribeWeb.DownloadLimiterTest do
  # the limiter and its config are global
  use ExUnit.Case, async: false

  import GlamScribe.TaskHelpers, only: [put_env: 2]

  alias GlamScribeWeb.{DownloadLimiter, FileResponse}

  setup do
    put_env(DownloadLimiter, per_ip: 2, total: 3)
    :ok
  end

  test "per-IP and total limits; explicit release" do
    assert {:ok, a} = DownloadLimiter.acquire("1.1.1.1")
    assert {:ok, b} = DownloadLimiter.acquire("1.1.1.1")
    assert {:error, :per_ip} = DownloadLimiter.acquire("1.1.1.1")
    assert {:ok, c} = DownloadLimiter.acquire("2.2.2.2")
    assert {:error, :total} = DownloadLimiter.acquire("3.3.3.3")
    assert DownloadLimiter.usage() == %{total: 3, by_ip: %{"1.1.1.1" => 2, "2.2.2.2" => 1}}

    Enum.each([a, b, c], &DownloadLimiter.release/1)
    # releasing twice is harmless
    DownloadLimiter.release(a)
    assert DownloadLimiter.usage() == %{total: 0, by_ip: %{}}
  end

  test "with_slot/2 releases even when the work raises" do
    assert {:ok, 42} = DownloadLimiter.with_slot("4.4.4.4", fn -> 42 end)
    assert_raise RuntimeError, fn -> DownloadLimiter.with_slot("4.4.4.4", fn -> raise "x" end) end
    assert DownloadLimiter.usage().total == 0
  end

  test "a request killed by its send deadline gives its slot back" do
    put_env(FileResponse, min_send_ms: 20, min_bytes_per_s: 1_000_000_000)
    test = self()
    path = Path.join(System.tmp_dir!(), "limiter_test_#{System.unique_integer([:positive])}")
    File.write!(path, "data")
    on_exit(fn -> File.rm(path) end)

    # an adapter whose send_file never returns, like a client that stopped reading
    pid =
      spawn(fn ->
        conn = %{Plug.Test.conn(:get, "/") | adapter: {__MODULE__.Stalled, test}}

        DownloadLimiter.with_slot("5.5.5.5", fn -> FileResponse.send(conn, path, 4, ~s("e")) end)
      end)

    ref = Process.monitor(pid)
    assert_receive :sending
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000
    _ = :sys.get_state(DownloadLimiter)
    assert DownloadLimiter.usage().total == 0
  end

  defmodule Stalled do
    @moduledoc false
    def send_file(test, _status, _headers, _path, _offset, _length) do
      send(test, :sending)
      receive do: (:never -> :ok)
    end
  end
end
