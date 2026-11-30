defmodule OcrRunner.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      OcrRunnerWeb.Telemetry,
      OcrRunner.Repo,
      {DNSCluster, query: Application.get_env(:ocr_runner, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: OcrRunner.PubSub},
      OcrRunner.ModelLimiter,
      OcrRunner.IIIF.ManifestStore,
      OcrRunner.ResponseCache,
      OcrRunnerWeb.DownloadLimiter,
      OcrRunner.RateLimiter,
      OcrRunner.Volunteer.SummaryCache,
      {Oban, oban_config()},
      # Start a worker by calling: OcrRunner.Worker.start_link(arg)
      # {OcrRunner.Worker, arg},
      # Start to serve requests, typically the last entry
      OcrRunnerWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: OcrRunner.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # what a node that serves the site runs (OCR_ROLE unset): admin collection
  # ingests, approved public manifest requests and collection download files
  # (served from its disk). All light: HTTP fetches and file writes.
  @web_queues [collections: 1, requests: 1, exports: 1]
  def web_queues, do: @web_queues

  @doc false
  # Oban's config with the node role's queue list (`:oban_queues`, set in
  # config/runtime.exs), which replaces config.exs's list instead of being
  # merged into it. `:web` means @web_queues on a node that serves HTTP
  # (`mix phx.server`, a release's bin/server) and none otherwise, so ad-hoc
  # `mix run` / `mix ocr.*` commands never pick up (and then orphan) jobs.
  def oban_config(serving? \\ Phoenix.Endpoint.server?(:ocr_runner, OcrRunnerWeb.Endpoint)) do
    config = Application.fetch_env!(:ocr_runner, Oban)

    case Application.fetch_env(:ocr_runner, :oban_queues) do
      {:ok, :web} -> Keyword.put(config, :queues, if(serving?, do: @web_queues, else: false))
      {:ok, queues} -> Keyword.put(config, :queues, queues)
      :error -> config
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    OcrRunnerWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
