defmodule Mix.Ocr.Boot do
  @moduledoc """
  Starts what the `ocr.*` CLI tasks need without the web server: the Repo,
  and optionally PubSub and Oban (without queues or plugins). Services that
  are already running (the app under test, `mix run`) are reused.
  """

  @doc "Start the Repo plus any of `:pubsub` and `:oban`; logs at :info (not under test)."
  def start(services \\ []) do
    Mix.Task.run("app.config")
    if Mix.env() != :test, do: Logger.configure(level: :info)

    {:ok, _} =
      Application.ensure_all_started([:ecto_sql, :postgrex, :req, :phoenix_pubsub, :oban])

    ensure_started(GlamScribe.Repo.start_link())

    if :pubsub in services,
      do: ensure_started(Phoenix.PubSub.Supervisor.start_link(name: GlamScribe.PubSub))

    if :oban in services do
      Application.fetch_env!(:glam_scribe, Oban)
      |> Keyword.merge(queues: false, plugins: false)
      |> Oban.start_link()
      |> ensure_started()
    end

    :ok
  end

  @doc "Accept a fresh start or an already-running process."
  def ensure_started({:ok, _}), do: :ok
  def ensure_started({:error, {:already_started, _}}), do: :ok
end
