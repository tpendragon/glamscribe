# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :glam_scribe,
  ecto_repos: [GlamScribe.Repo],
  generators: [timestamp_type: :utc_datetime]

config :glam_scribe,
  ollama_url: System.get_env("OLLAMA_URL", "http://localhost:11434"),
  openai_url: System.get_env("OPENAI_URL", "http://localhost:8080"),
  image_cache: Path.expand("../priv/cache/images", __DIR__),
  # pre-generated collection downloads (GlamScribe.CollectionExports)
  collection_exports_dir: Path.expand("../priv/cache/exports", __DIR__),
  # header carrying the real client IP behind a proxy (GlamScribeWeb.ClientIP);
  # nil: use the socket's peer address
  client_ip_header: nil

# regenerate a collection's export at most every 10 minutes while it changes
config :glam_scribe, GlamScribe.CollectionExports, debounce_s: 600

# concurrent collection downloads per client IP / in total
config :glam_scribe, GlamScribeWeb.DownloadLimiter, per_ip: 2, total: 32

# /api/v1 requests per minute, per client IP and per worker account
config :glam_scribe, GlamScribeWeb.Plugs.RateLimit,
  per_ip_per_minute: 600,
  per_token_per_minute: 240

# the contribute page's totals and leaderboard: computed at most this often
config :glam_scribe, GlamScribe.Volunteer.SummaryCache,
  interval_ms: 10_000,
  demand_interval_ms: 10_000

# Volunteer leases and sign-ups: live leases a worker may hold, leases it
# may be granted per hour (browser-only tokens / trusted ones), and new
# accounts per client IP per hour
config :glam_scribe, GlamScribe.Volunteer,
  max_leases: [browser: 2, trusted: 8],
  leases_per_hour: [browser: 900, trusted: 3600],
  registrations_per_ip_per_hour: 10

config :glam_scribe, Oban,
  engine: Oban.Engines.Basic,
  repo: GlamScribe.Repo,
  # collections: 1, so one collection at a time fetches Figgy manifests;
  # exports: collection download files, written where they are served;
  # requests: public manifest requests, one fetch each (GlamScribe.ManifestRequests)
  queues: [evals: 1, collections: 1, exports: 1, requests: 1],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 24 * 3600},
    # rescue jobs orphaned by a killed node (evals can take hours)
    {Oban.Plugins.Lifeline, rescue_after: :timer.hours(7)}
  ]

# Admin sign-in: Google only (GlamScribeWeb.AuthController). Client id and
# secret come from GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET (runtime.exs);
# admins are ADMIN_EMAILS (comma-separated).
config :ueberauth, Ueberauth,
  providers: [
    google: {Ueberauth.Strategy.Google, [default_scope: "email", prompt: "select_account"]}
  ]

config :ueberauth, Ueberauth.Strategy.Google.OAuth, client_id: nil, client_secret: nil

# set from ADMIN_EMAILS in runtime.exs (required in prod)
config :glam_scribe, :admin_emails, []

# Configure the endpoint
config :glam_scribe, GlamScribeWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: GlamScribeWeb.ErrorHTML, json: GlamScribeWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: GlamScribe.PubSub,
  live_view: [signing_salt: "9WB9uixl"],
  # a client that stops reading is dropped after send_timeout (a stalled
  # download can't hold its connection forever), an idle one after
  # read_timeout
  http: [
    thousand_island_options: [
      read_timeout: 60_000,
      transport_options: [send_timeout: 30_000, send_timeout_close: true]
    ]
  ]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  glam_scribe: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.3",
  glam_scribe: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
