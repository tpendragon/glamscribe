import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :ocr_runner, OcrRunner.Repo,
  database: Path.expand("../ocr_runner_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :ocr_runner, OcrRunnerWeb.Endpoint,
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

config :ocr_runner, Oban, testing: :manual

# tests stub the layout service over HTTP; the ONNX backend has its own tests
config :ocr_runner, layout_backend: :http

# eval runs made in tests write their JSON copies outside the repo
config :ocr_runner, eval_runs_dir: Path.join(System.tmp_dir!(), "ocr_runner_test_runs")

# routing approvals: no cross-test caching
config :ocr_runner, routing_cache_ms: 0
