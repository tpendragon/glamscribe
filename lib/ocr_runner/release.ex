defmodule OcrRunner.Release do
  @moduledoc """
  Tasks run from a release, where Mix isn't available:

      bin/ocr_runner eval "OcrRunner.Release.migrate()"
      bin/ocr_runner eval "OcrRunner.Release.rollback(OcrRunner.Repo, 20261129054958)"
  """
  @app :ocr_runner

  @doc "Runs every pending migration of every repo."
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end

    :ok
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
