defmodule GlamScribe.Release do
  @moduledoc """
  Tasks run from a release, where Mix isn't available. The image has no shell
  or release scripts: its entrypoint takes the boot arguments, so a task is

      docker run ... glamscribe -boot /app/releases/current/start_clean \\
        -extra --eval "GlamScribe.Release.setup()"

  with `migrate()`, `import_gold()`, `load_evals()` or
  `rollback(GlamScribe.Repo, 20261129054958)` in place of `setup()`.
  """
  @app :glam_scribe

  @doc """
  What each deploy runs before the new release serves (fly.toml's
  `release_command`): `migrate/0`, then `import_gold/0` and `load_evals/0`.
  """
  def setup do
    :ok = migrate()
    _ = import_gold()
    _ = load_evals()
    :ok
  end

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
  release); idempotent, so `setup/0` runs it on every deploy. Returns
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

  @doc """
  Loads the published eval results shipped in the release
  (`GlamScribe.Evals.Published.load/0`: changed files replace their runs,
  unpublished ones go); `setup/0` runs it on every deploy.
  """
  def load_evals do
    load_app()

    [r] =
      for repo <- repos() do
        {:ok, r, _} =
          Ecto.Migrator.with_repo(repo, fn _ -> GlamScribe.Evals.Published.load() end)

        r
      end

    r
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
