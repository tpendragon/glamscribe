defmodule GlamScribe.ReleaseTest do
  # the migrator runs outside the test process: shared sandbox
  use GlamScribe.DataCase, async: false

  alias GlamScribe.Release

  test "migrate runs with every migration already applied" do
    assert Release.migrate() == :ok

    versions = Ecto.Migrator.migrated_versions(GlamScribe.Repo)
    assert 20_261_129_054_958 in versions
  end

  test "import_gold creates the eval set's gold pages, and running it again changes nothing" do
    n = Release.import_gold()
    assert n == length(GlamScribe.Evals.gold_pages()) and n > 0

    count = fn ->
      GlamScribe.Repo.aggregate(
        Ecto.Query.where(GlamScribe.Library.Page, [p], not is_nil(p.gold_text)),
        :count
      )
    end

    assert count.() == n
    assert Release.import_gold() == n
    assert count.() == n
  end

  test "setup migrates, then imports the gold pages and the published evals" do
    assert Release.setup() == :ok

    assert GlamScribe.Repo.exists?(
             Ecto.Query.where(GlamScribe.Library.Page, [p], not is_nil(p.gold_text))
           )
  end

  test "each Fly deploy runs setup before the new release serves" do
    fly = File.read!(Path.expand("../../fly.toml", __DIR__))

    assert fly =~
             ~s|release_command = "-boot /app/releases/current/start_clean -extra --eval GlamScribe.Release.setup()"|
  end

  test "rollback to a version past every migration reverts nothing" do
    assert Release.rollback(GlamScribe.Repo, 99_999_999_999_999) == :ok
    assert Ecto.Migrator.migrated_versions(GlamScribe.Repo) != []
  end
end
