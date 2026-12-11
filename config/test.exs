import Config

# Configure your database: the Lando `test_database` service (port 5441),
# overridable with DATABASE_HOST/DATABASE_PORT/... env vars (e.g. in CI).
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :glam_scribe, GlamScribe.Repo,
  username: System.get_env("DATABASE_USER", "postgres"),
  password: System.get_env("DATABASE_PASSWORD", ""),
  hostname: System.get_env("DATABASE_HOST", "localhost"),
  port: String.to_integer(System.get_env("DATABASE_TEST_PORT", "5441")),
  database: "glam_scribe_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool_size: System.schedulers_online() * 2,
  pool: Ecto.Adapters.SQL.Sandbox

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :glam_scribe, GlamScribeWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "mZQAhfqf8OLVKpZUV5lYpDMI3ll0qk2RJSbZqQarhFF09CYF/I4c8ir+9MyIddYo",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :glam_scribe, Oban, testing: :manual

# collection download files (tests point it at their own tmp dirs)
config :glam_scribe,
  collection_exports_dir: Path.join(System.tmp_dir!(), "glam_scribe_test_exports")

# tests say what layout detection returns (GlamScribe.FakeLayout); the ONNX
# model (GlamScribe.LayoutModel) has its own tests
config :glam_scribe, layout_detector: GlamScribe.FakeLayout

# routing tests run against a fixed table (the one they were written for),
# so approving new routes doesn't rewrite them; RoutingPolicyTest checks the
# shipped priv/routing/approved.json itself
config :glam_scribe,
  routing_approved: Path.expand("../test/support/fixtures/routing_approved.json", __DIR__)

# eval runs made in tests write their JSON copies outside the repo
config :glam_scribe, eval_runs_dir: Path.join(System.tmp_dir!(), "glam_scribe_test_runs")

# routing approvals: no cross-test caching
config :glam_scribe, routing_cache_ms: 0

# request limits out of the way (their own tests set them); the contribute
# page's summary uncached and refreshed at once
config :glam_scribe, GlamScribeWeb.Plugs.RateLimit,
  per_ip_per_minute: 1_000_000,
  per_token_per_minute: 1_000_000

config :glam_scribe, GlamScribe.Volunteer.SummaryCache,
  interval_ms: 0,
  demand_interval_ms: 0

config :glam_scribe, GlamScribe.Volunteer,
  leases_per_hour: [browser: 1_000_000, trusted: 1_000_000],
  registrations_per_ip_per_hour: 1_000_000

# every HTTP request (GlamScribe.HTTP) goes to the test's Req.Test stub
# (GlamScribe.HTTPStub), without retry backoff; fetched images aren't cached.
# LIVE_HTTP=1 lifts the stub for CI's setup steps (mix ocr.fetch_models,
# mix ocr.evals.fetch_images), which run in the test env but need the network.
config :glam_scribe,
  req_options:
    if(System.get_env("LIVE_HTTP") == "1",
      do: [],
      else: [plug: {Req.Test, GlamScribe.HTTPStub}, retry: false]
    )

config :glam_scribe, image_cache: nil

# requested hosts resolve to a public address without DNS (GlamScribe.PublicAddress);
# tests of the address check pass ManifestRequests.ingest/2 their own :resolve
config :glam_scribe, request_resolve: fn _host -> {:ok, [{93, 184, 215, 14}]} end

# digital-collections scraping: no politeness pauses
config :glam_scribe, GlamScribe.Collections, item_delay_ms: 0

# admin sign-in: a fake Google client and test admins
config :ueberauth, Ueberauth.Strategy.Google.OAuth,
  client_id: "test-client-id",
  client_secret: "test-client-secret"

config :glam_scribe, :admin_emails, ["admin@example.com", "Second.Admin@Example.com"]

# the volunteer worker's files at /volunteer, as in dev and prod (their cache
# headers are tested)
config :glam_scribe, serve_browser_worker: true

# tests don't wait a second between stubbed manifest fetches; the throttle
# itself is tested with explicit intervals
config :glam_scribe, GlamScribe.HostThrottle, interval_ms: 0

# viewer-driven requests run in the request, so tests see them at once
config :glam_scribe, GlamScribe.ViewerDemand, async: false

# an approval routes waiting pages again in the test's own process
# (GlamScribe.Reroute), not a background task outliving the test
config :glam_scribe, reroute_after_approval: :sync
