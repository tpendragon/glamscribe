defmodule GlamScribe.Release do
  @moduledoc """
  Tasks run from a release, where Mix isn't available:

      bin/glam_scribe eval "GlamScribe.Release.migrate()"
      bin/glam_scribe eval "GlamScribe.Release.import_gold()"
      bin/glam_scribe eval "GlamScribe.Release.rollback(GlamScribe.Repo, 20261129054958)"
  """
  @app :glam_scribe

  @doc "Runs every pending migration of every repo."
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
  end

  @doc """
  Creates or refreshes the hidden gold pages volunteers are tested on
  (`GlamScribe.Volunteer.import_gold/0`, from the eval set shipped in the
  release); idempotent, so `bin/migrate` runs it on every deploy. Returns
  how many gold pages there are.
  """
  def import_gold do
    load_app()

    [n] =
      for repo <- repos() do
        {:ok, n, _} =
          Ecto.Migrator.with_repo(repo, fn _ -> GlamScribe.Volunteer.import_gold() end)

        n
      end

    n
  end

  @doc "Rolls `repo` back to (and excluding) migration `version`."
  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
    :ok
  end

  defp repos, do: Application.fetch_env!(@app, :ecto_repos)

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
