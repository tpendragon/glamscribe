defmodule OcrRunner.SqliteImportTest do
  # resets id sequences, so not alongside tests inserting eval runs
  use OcrRunner.DataCase, async: false

  import ExUnit.CaptureIO
  alias OcrRunner.{Repo, SqliteImport}
  alias OcrRunner.Evals.{Result, Run}
  alias OcrRunner.Routing.Approval

  @moduletag :sqlite3

  # the SQLite-era schema, with rows written the way ecto_sqlite3 wrote them
  # (maps as JSON text, region lists as JSON arrays of JSON strings, whole
  # floats as integers, timestamps as ISO text)
  @fixture ~S"""
  CREATE TABLE eval_runs ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "pipeline" TEXT NOT NULL, "notes" TEXT, "config" TEXT DEFAULT ('{}'), "summary" TEXT DEFAULT ('{}'), "status" TEXT DEFAULT 'running', "inserted_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
  CREATE TABLE eval_results ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "eval_run_id" INTEGER NOT NULL REFERENCES eval_runs(id), "page_key" TEXT NOT NULL, "category" TEXT, "cer" NUMERIC, "wer" NUMERIC, "bow_f1" NUMERIC, "elapsed_ms" INTEGER, "output" TEXT, "regions" TEXT DEFAULT ('[]'), "stats" TEXT DEFAULT ('{}'), "inserted_at" TEXT NOT NULL, "updated_at" TEXT NOT NULL);
  CREATE TABLE routing_approvals ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "cell_id" TEXT NOT NULL, "accurate" TEXT NOT NULL, "volunteer" TEXT NOT NULL, "read" TEXT, "evidence" TEXT DEFAULT ('{}'), "approved_by" TEXT, "inserted_at" TEXT NOT NULL);
  CREATE TABLE items ("id" TEXT PRIMARY KEY, "label" TEXT);
  INSERT INTO items VALUES ('not-copied', 'Library items start fresh');
  INSERT INTO eval_runs VALUES (3, 'glm', 'baseline', '{"layout":false}', '{"overall":{"cer_w":0.1}}', 'done', '2026-11-26T01:43:15', '2026-11-26T02:00:00');
  INSERT INTO eval_runs VALUES (41, 'chandra-page', NULL, '{}', '{}', 'running', '2026-11-27T10:00:00', '2026-11-27T10:00:00');
  INSERT INTO eval_results VALUES (7, 3, 'en_print__a_001', 'en_print', 0, 1, 0.75, 1200, 'Some text', '["{\"bbox\":[1,2,3,4],\"label\":\"text\"}"]', '{"ref_chars":100}', '2026-11-26T01:43:24', '2026-11-26T01:43:24');
  INSERT INTO eval_results VALUES (90, 41, 'zh_toc__b_002', 'zh_toc', 0.25, NULL, NULL, NULL, NULL, '[]', '{}', '2026-11-27T10:01:00', '2026-11-27T10:01:00');
  INSERT INTO routing_approvals VALUES (5, 'chinese-toc', 'chandra-page', 'browser-lighton3-4b', '{"max_side":1024,"mode":"page"}', '{"pages":6}', 'web', '2026-11-28T10:30:55');
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "sqlite_import_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "old_dev.db")
    {_, 0} = System.cmd("sqlite3", [path, @fixture])
    %{path: path}
  end

  test "copies eval runs, results and approvals with their ids", %{path: path} do
    assert {:ok, counts} = SqliteImport.run(path)
    assert counts == %{"eval_runs" => 2, "eval_results" => 2, "routing_approvals" => 1}

    run = Repo.get!(Run, 3)
    assert run.config == %{"layout" => false}
    assert run.summary["overall"]["cer_w"] == 0.1
    assert run.inserted_at == ~N[2026-11-26 01:43:15]

    r = Repo.get!(Result, 7)
    assert r.eval_run_id == 3
    assert r.cer === 0.0 and r.wer === 1.0
    assert r.regions == [%{"bbox" => [1, 2, 3, 4], "label" => "text"}]
    assert r.stats == %{"ref_chars" => 100}

    empty = Repo.get!(Result, 90)
    assert empty.regions == [] and is_nil(empty.wer) and empty.cer == 0.25

    a = Repo.get!(Approval, 5)
    assert a.read == %{"max_side" => 1024, "mode" => "page"}
    assert a.inserted_at == ~N[2026-11-28 10:30:55]

    refute Repo.exists?(OcrRunner.Library.Item)
  end

  test "resets the id sequences past the copied ids", %{path: path} do
    {:ok, _} = SqliteImport.run(path)

    assert Repo.insert!(%Run{pipeline: "new"}).id == 42
    assert Repo.insert!(%Result{eval_run_id: 3, page_key: "k"}).id == 91
    assert Repo.insert!(%Approval{cell_id: "c", accurate: "a", volunteer: "v"}).id == 6
  end

  test "refuses to import into non-empty tables and copies nothing", %{path: path} do
    Repo.insert!(%Approval{cell_id: "c", accurate: "a", volunteer: "v"})

    assert {:error, msg} = SqliteImport.run(path)
    assert msg =~ "routing_approvals"
    refute Repo.exists?(Run)
  end

  test "rolls back everything when a table can't be read", %{path: path} do
    {_, 0} = System.cmd("sqlite3", [path, "DROP TABLE routing_approvals"])

    assert {:error, msg} = SqliteImport.run(path)
    assert msg =~ "routing_approvals"
    refute Repo.exists?(Run)
    refute Repo.exists?(Result)
  end

  test "a fractional value in an integer column is rounded", %{path: path} do
    {_, 0} =
      System.cmd("sqlite3", [
        path,
        "INSERT INTO eval_results VALUES (91, 3, 'k', 'c', 0, 0, 0, 12.6, '', '[]', '{}', " <>
          "'2026-11-26T01:43:24', '2026-11-26T01:43:24')"
      ])

    {:ok, _} = SqliteImport.run(path)
    assert Repo.get!(Result, 91).elapsed_ms == 13
  end

  test "reports a missing file or sqlite3 binary" do
    assert {:error, "no SQLite database at" <> _} = SqliteImport.run("/nonexistent/x.db")

    assert {:error, "the sqlite3 command-line tool" <> _} =
             SqliteImport.run("/nonexistent/x.db", sqlite3: "no-such-sqlite3")
  end

  test "never writes to the SQLite file", %{path: path} do
    before = File.read!(path)
    {:ok, _} = SqliteImport.run(path)
    assert File.read!(path) == before
  end

  describe "mix ocr.import_sqlite" do
    test "imports and prints row counts", %{path: path} do
      out = capture_io(fn -> Mix.Tasks.Ocr.ImportSqlite.run([path]) end)
      assert out =~ "eval_results: 2 rows"
      assert out =~ "eval_runs: 2 rows"
      assert out =~ "routing_approvals: 1 rows"
    end

    test "fails with a usage message without exactly one path" do
      assert_raise Mix.Error, ~r/usage/, fn -> Mix.Tasks.Ocr.ImportSqlite.run([]) end
      assert_raise Mix.Error, ~r/usage/, fn -> Mix.Tasks.Ocr.ImportSqlite.run(["a", "b"]) end
    end

    test "raises on an import error" do
      assert_raise Mix.Error, ~r/no SQLite database/, fn ->
        Mix.Tasks.Ocr.ImportSqlite.run(["/nonexistent/x.db"])
      end
    end
  end
end
