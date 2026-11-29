import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/ocr_runner start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :ocr_runner, OcrRunnerWeb.Endpoint, server: true
end

config :ocr_runner, OcrRunnerWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :ocr_runner, OcrRunnerWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/ocr_runner_web/router\.ex$"E,
        ~r"lib/ocr_runner_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  # where fetched IIIF images are cached (default in prod.exs: a tmp dir);
  # point it at a mounted volume to keep the cache across restarts
  if dir = System.get_env("IMAGE_CACHE_DIR"), do: config(:ocr_runner, image_cache: dir)

  # collection download files (OcrRunner.CollectionExports); on fly, a
  # volume (e.g. /data/exports) keeps them across deploys
  if dir = System.get_env("COLLECTION_EXPORTS_DIR"),
    do: config(:ocr_runner, collection_exports_dir: dir)

  # the real client IP behind the proxy, for per-client download limits:
  # Fly's edge sets Fly-Client-IP. Set CLIENT_IP_HEADER="" when not behind
  # a proxy that always sets the header (it would be spoofable).
  config :ocr_runner,
    client_ip_header: System.get_env("CLIENT_IP_HEADER", "fly-client-ip")

  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :ocr_runner, OcrRunner.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :ocr_runner, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :ocr_runner, OcrRunnerWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :ocr_runner, OcrRunnerWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :ocr_runner, OcrRunnerWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end

# Admin sign-in with Google. Without GOOGLE_CLIENT_ID/GOOGLE_CLIENT_SECRET
# the "Sign in" link just says sign-in isn't configured. Admins are
# ADMIN_EMAILS (comma-separated, case-insensitive; default treydt@gmail.com);
# tests use their own list (config/test.exs).
google_client_id = System.get_env("GOOGLE_CLIENT_ID")
google_client_secret = System.get_env("GOOGLE_CLIENT_SECRET")

if google_client_id && google_client_secret do
  config :ueberauth, Ueberauth.Strategy.Google.OAuth,
    client_id: google_client_id,
    client_secret: google_client_secret
end

if config_env() != :test do
  admin_emails =
    System.get_env("ADMIN_EMAILS", "treydt@gmail.com")
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))

  config :ocr_runner, :admin_emails, admin_emails
end

# OCR_RUNTIME=gguf routes to llama-server (bin/llama) models where available.
case System.get_env("OCR_RUNTIME") do
  "gguf" -> config :ocr_runner, ocr_runtime: :gguf
  "native" -> config :ocr_runner, ocr_runtime: :native
  _ -> :ok
end

# OCR_LAYOUT_BACKEND=ortex|http overrides the layout backend.
case System.get_env("OCR_LAYOUT_BACKEND") do
  "ortex" -> config :ocr_runner, layout_backend: :ortex
  "http" -> config :ocr_runner, layout_backend: :http
  _ -> :ok
end

# Volunteer coordinator: OCR_VOLUNTEER_TOKENS="token1:alice,token2:bob",
# OCR_VOLUNTEER_GOLD_RATE=0.1 (share of leases that are hidden gold pages).
if tokens = System.get_env("OCR_VOLUNTEER_TOKENS") do
  tokens =
    for pair <- String.split(tokens, ",", trim: true), into: %{} do
      [t, name] = String.split(pair, ":", parts: 2)
      {String.trim(t), String.trim(name)}
    end

  config :ocr_runner, OcrRunner.Volunteer, tokens: tokens
end

if gold = System.get_env("OCR_VOLUNTEER_GOLD_RATE") do
  case Float.parse(gold) do
    {v, _} -> config :ocr_runner, OcrRunner.Volunteer, gold_rate: v
    :error -> :ok
  end
end

# Abuse limits (defaults in config.exs): OCR_API_PER_IP_PER_MINUTE,
# OCR_API_PER_TOKEN_PER_MINUTE (/api/v1 requests), OCR_VOLUNTEER_MAX_LEASES
# and OCR_CLI_MAX_LEASES (live leases per browser-only / trusted worker),
# OCR_VOLUNTEER_LEASES_PER_HOUR and OCR_CLI_LEASES_PER_HOUR,
# OCR_REGISTRATIONS_PER_IP_PER_HOUR.
int_env = fn name ->
  case Integer.parse(System.get_env(name) || "") do
    {n, ""} when n > 0 -> n
    _ -> nil
  end
end

api_limits =
  [
    per_ip_per_minute: int_env.("OCR_API_PER_IP_PER_MINUTE"),
    per_token_per_minute: int_env.("OCR_API_PER_TOKEN_PER_MINUTE")
  ]
  |> Enum.reject(fn {_, v} -> is_nil(v) end)

if api_limits != [], do: config(:ocr_runner, OcrRunnerWeb.Plugs.RateLimit, api_limits)

pair = fn browser, trusted ->
  Enum.reject([browser: int_env.(browser), trusted: int_env.(trusted)], fn {_, v} -> is_nil(v) end)
end

volunteer_limits =
  [
    max_leases: pair.("OCR_VOLUNTEER_MAX_LEASES", "OCR_CLI_MAX_LEASES"),
    leases_per_hour: pair.("OCR_VOLUNTEER_LEASES_PER_HOUR", "OCR_CLI_LEASES_PER_HOUR")
  ]
  |> Enum.reject(fn {_, v} -> v == [] end)
  |> then(fn limits ->
    case int_env.("OCR_REGISTRATIONS_PER_IP_PER_HOUR") do
      nil -> limits
      n -> Keyword.put(limits, :registrations_per_ip_per_hour, n)
    end
  end)

if volunteer_limits != [], do: config(:ocr_runner, OcrRunner.Volunteer, volunteer_limits)

# OCR_VOLUNTEER_REGISTRATION=open lets anyone self-register at /contribute
# (default: closed, only OCR_VOLUNTEER_TOKENS may work).
case System.get_env("OCR_VOLUNTEER_REGISTRATION") do
  "open" -> config :ocr_runner, OcrRunner.Volunteer, registration: :open
  "closed" -> config :ocr_runner, OcrRunner.Volunteer, registration: :closed
  _ -> :ok
end

# Where queued pages are read: volunteers (default: offered at /contribute,
# read by browsers and command-line volunteers) or OCR_PROCESS_WITH=local
# (Oban jobs for our own OCR_ROLE=worker node).
case System.get_env("OCR_PROCESS_WITH") do
  "local" -> config :ocr_runner, :process_with, :local
  "volunteers" -> config :ocr_runner, :process_with, :volunteers
  _ -> :ok
end

# Node roles. Only a node that asks for it runs Oban queues, so ad-hoc
# `mix run` / `mix ocr.*` commands never pick up (and then orphan) jobs.
#   OCR_ROLE unset or web — UI/tasks; enqueues jobs but runs no queues,
#                           except in prod, where the web node also runs the
#                           light :collections queue (admin collection ingests:
#                           HTTP only) and :exports (collection download
#                           files, served from this node's disk), since a
#                           deployment is usually one node
#   OCR_ROLE=worker       — runs Oban queues; no HTTP endpoint (bin/worker).
#                           In prod not :exports: the files belong on the
#                           web node (unless both share the exports volume)
#   OCR_ROLE=all          — single node: UI and queues
# A separate worker node keeps long evals/OCR jobs safe from dev code reloads.
#
# The queue list goes in :oban_queues (applied by OcrRunner.Application),
# not under Oban's own config: config files deep-merge keyword lists, so
# `queues: [collections: 1]` here would be merged into config.exs's list
# and leave every queue running.
if config_env() != :test do
  case System.get_env("OCR_ROLE") do
    "worker" ->
      config :ocr_runner, OcrRunnerWeb.Endpoint, server: false

      if config_env() == :prod,
        do: config(:ocr_runner, :oban_queues, pages: 2, items: 1, evals: 1, collections: 1)

    "all" ->
      :ok

    _ ->
      config :ocr_runner,
             :oban_queues,
             if(config_env() == :prod, do: [collections: 1, exports: 1], else: false)
  end
end
