defmodule GlamScribeWeb.WorkerVersionTest do
  use GlamScribeWeb.ConnCase, async: true

  alias GlamScribeWeb.WorkerVersion

  @tag :tmp_dir
  test "the version is a hash of the worker's files, and changes with them", %{tmp_dir: dir} do
    assert WorkerVersion.compute(dir) == nil

    File.write!(Path.join(dir, "worker.js"), "one")
    v1 = WorkerVersion.compute(dir)
    assert v1 =~ ~r/^[0-9a-f]{12}$/

    # files the site doesn't serve as the worker don't count
    File.write!(Path.join(dir, "notes.txt"), "anything")
    assert WorkerVersion.compute(dir) == v1

    File.write!(Path.join(dir, "ocr.js"), "two")
    v2 = WorkerVersion.compute(dir)
    refute v2 == v1

    File.write!(Path.join(dir, "ocr.js"), "three")
    refute WorkerVersion.compute(dir) in [v1, v2]
  end

  test "volunteer API answers say the worker version, refusals included", %{conn: conn} do
    v = WorkerVersion.current()
    assert v == WorkerVersion.compute() and is_binary(v)
    # (the same, from the cache)
    assert WorkerVersion.current() == v

    conn = get(conn, ~p"/api/v1/demand")
    assert conn.status == 401
    assert get_resp_header(conn, "x-worker-version") == [v]
  end

  test "no header when the site serves no worker files" do
    :persistent_term.put(WorkerVersion, nil)
    on_exit(fn -> :persistent_term.erase(WorkerVersion) end)

    conn = GlamScribeWeb.Plugs.WorkerVersion.call(Phoenix.ConnTest.build_conn(), [])
    assert get_resp_header(conn, "x-worker-version") == []
  end
end
