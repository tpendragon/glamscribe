defmodule Mix.Tasks.Ocr.ImportSqliteTaskTest do
  @moduledoc """
  The task's own paths, without the sqlite3 CLI (the importer itself is
  tested against a real SQLite file in sqlite_import_test.exs, tagged
  :sqlite3): `true` stands in for a sqlite3 that returns no rows, `false`
  for one that fails.
  """
  use OcrRunner.DataCase, async: false

  import OcrRunner.TaskHelpers
  alias Mix.Tasks.Ocr.ImportSqlite

  setup do
    capture_shell()
    path = Path.join(System.tmp_dir!(), "dev_#{System.unique_integer([:positive])}.db")
    File.write!(path, "")
    on_exit(fn -> File.rm(path) end)
    %{db: path}
  end

  test "prints the rows copied per table", %{db: db} do
    ImportSqlite.run([db, "--sqlite3", "true"])
    out = shell_output()
    assert {:info, "eval_runs: 0 rows"} in out
    assert {:info, "routing_approvals: 0 rows"} in out
  end

  test "a failing sqlite3 fails the task", %{db: db} do
    assert_raise Mix.Error, ~r/import failed: sqlite3 failed/, fn ->
      ImportSqlite.run([db, "--sqlite3", "false"])
    end
  end

  test "usage" do
    assert_raise Mix.Error, ~r/usage/, fn -> ImportSqlite.run(["--bogus"]) end
  end
end
