defmodule GlamScribe.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # on Fly, this machine's Erlang node (the image has no start script)
    GlamScribe.Distribution.start()

    # where bulk downloads are kept; refuses to start on a partial bucket config
    GlamScribe.ExportStore.setup!()

    children = [
      GlamScribeWeb.Telemetry,
      GlamScribe.Repo,
      {DNSCluster, query: Application.get_env(:glam_scribe, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: GlamScribe.PubSub},
      GlamScribe.ModelLimiter,
      GlamScribe.IIIF.ManifestStore,
      GlamScribe.ResponseCache,
      GlamScribeWeb.DownloadLimiter,
      GlamScribe.RateLimiter,
      GlamScribe.Search.Slots,
      GlamScribe.Volunteer.SummaryCache,
      {Task.Supervisor, name: GlamScribe.TaskSupervisor},
      GlamScribe.ViewerDemand,
      {Oban, oban_config()},
      # Start a worker by calling: GlamScribe.Worker.start_link(arg)
      # {GlamScribe.Worker, arg},
      # Start to serve requests, typically the last entry
      GlamScribeWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: GlamScribe.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # what a node that serves the site runs (OCR_ROLE unset): admin collection
  # ingests, approved public manifest requests and bulk download files
  # (GlamScribe.CollectionExports). All light: HTTP fetches and file writes.
  @web_queues [collections: 1, requests: 1, exports: 1]
  def web_queues, do: @web_queues

  @doc false
  # Oban's config with the node role's queue list (`:oban_queues`, set in
  # config/runtime.exs), which replaces config.exs's list instead of being
  # merged into it. `:web` means @web_queues on a node that serves HTTP
  # (`mix phx.server`, the release with PHX_SERVER=true) and none otherwise, so ad-hoc
  # `mix run` / `mix ocr.*` commands never pick up (and then orphan) jobs.
  def oban_config(serving? \\ Phoenix.Endpoint.server?(:glam_scribe, GlamScribeWeb.Endpoint)) do
    config = Application.fetch_env!(:glam_scribe, Oban)

    case Application.fetch_env(:glam_scribe, :oban_queues) do
      {:ok, :web} -> Keyword.put(config, :queues, if(serving?, do: @web_queues, else: false))
      {:ok, queues} -> Keyword.put(config, :queues, queues)
      :error -> config
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    GlamScribeWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
