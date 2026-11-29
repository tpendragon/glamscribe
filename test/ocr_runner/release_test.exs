defmodule OcrRunner.ReleaseTest do
  # the migrator runs outside the test process: shared sandbox
  use OcrRunner.DataCase, async: false

  alias OcrRunner.Release

  test "migrate runs with every migration already applied" do
    assert Release.migrate() == :ok

    versions = Ecto.Migrator.migrated_versions(OcrRunner.Repo)
    assert 20_261_129_054_958 in versions
  end

  test "rollback to a version past every migration reverts nothing" do
    assert Release.rollback(OcrRunner.Repo, 99_999_999_999_999) == :ok
    assert Ecto.Migrator.migrated_versions(OcrRunner.Repo) != []
  end
end
