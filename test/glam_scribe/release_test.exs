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

  test "bin/migrate imports the gold pages and the published evals after migrating" do
    script = File.read!(Path.expand("../../rel/overlays/bin/migrate", __DIR__))

    assert script =~
             ~s|GlamScribe.Release.migrate(); GlamScribe.Release.import_gold(); GlamScribe.Release.load_evals()|
  end

  test "rollback to a version past every migration reverts nothing" do
    assert Release.rollback(GlamScribe.Repo, 99_999_999_999_999) == :ok
    assert Ecto.Migrator.migrated_versions(GlamScribe.Repo) != []
  end
end
