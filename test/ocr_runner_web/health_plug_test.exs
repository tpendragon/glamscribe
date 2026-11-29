defmodule OcrRunnerWeb.HealthPlugTest do
  use OcrRunnerWeb.ConnCase, async: true

  alias OcrRunnerWeb.HealthPlug

  test "GET /health answers 200 when the database does", %{conn: conn} do
    conn = get(conn, "/health")
    assert conn.status == 200
    assert conn.resp_body == "ok"
    assert ["text/plain" <> _] = get_resp_header(conn, "content-type")
  end

  test "HEAD /health works too", %{conn: conn} do
    assert head(conn, "/health").status == 200
  end

  test "503 when the check fails" do
    conn = Plug.Test.conn(:get, "/health") |> HealthPlug.call(check: fn -> false end)
    assert conn.status == 503
    assert conn.halted
  end

  test "other paths and methods pass through" do
    for conn <- [Plug.Test.conn(:get, "/"), Plug.Test.conn(:post, "/health")] do
      out = HealthPlug.call(conn, HealthPlug.init([]))
      refute out.halted
      assert out.state == :unset
    end
  end

  test "db_ok? is true against the test database" do
    assert HealthPlug.db_ok?()
  end
end
