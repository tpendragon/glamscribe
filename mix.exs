defmodule GlamScribe.MixProject do
  use Mix.Project

  def project do
    [
      app: :glam_scribe,
      version: "0.1.0",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      test_coverage: [tool: ExCoveralls],
      # Hex waits 4 days before resolving a new release (matches renovate.json)
      hex: [cooldown: "4d"]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {GlamScribe.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  def cli do
    [
      preferred_envs: [
        precommit: :test,
        coveralls: :test,
        "coveralls.detail": :test,
        "coveralls.html": :test,
        "coveralls.json": :test,
        "coveralls.github": :test
      ]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8.19"},
      {:phoenix_ecto, "~> 4.7.1"},
      {:ecto_sql, "~> 3.15.0"},
      {:postgrex, "~> 0.23.1"},
      {:phoenix_html, "~> 4.4.0"},
      {:phoenix_live_reload, "~> 1.7.0", only: :dev},
      {:phoenix_live_view, "~> 1.2.18"},
      {:lazy_html, "~> 0.1.16", only: :test},
      {:excoveralls, "~> 0.18.5", only: :test},
      {:phoenix_live_dashboard, "~> 0.9.1"},
      {:esbuild, "~> 0.10.1", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5.2", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:daisyui,
       github: "saadeghi/daisyui",
       tag: "v5.8.3",
       sparse: "packages/bundle",
       app: false,
       compile: false,
       depth: 1},
      {:telemetry_metrics, "~> 1.2.0"},
      {:telemetry_poller, "~> 1.3.0"},
      {:jason, "~> 1.4.5"},
      {:dns_cluster, "~> 0.3.1"},
      {:bandit, "~> 1.16.0"},
      {:req, "~> 0.7.5"},
      # language from OCR text, for items whose catalog record names none
      {:paasaa, "~> 1.0.0"},
      {:oban, "~> 2.24.3"},
      {:ortex, "~> 0.1.10"},
      {:stb_image, "~> 1.0.1"},
      {:oban_web, "~> 2.13.4"},
      {:ueberauth, "~> 0.11.0"},
      {:ueberauth_google, "~> 0.13.0"},
      {:igniter, "~> 0.9.0", only: [:dev]}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      coveralls: ["ecto.create --quiet", "ecto.migrate --quiet", "coveralls"],
      "coveralls.github": ["ecto.create --quiet", "ecto.migrate --quiet", "coveralls.github"],
      "coveralls.html": ["ecto.create --quiet", "ecto.migrate --quiet", "coveralls.html"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile", "tailwind glam_scribe", "esbuild glam_scribe"],
      "assets.deploy": [
        "tailwind glam_scribe --minify",
        "esbuild glam_scribe --minify",
        "phx.digest"
      ],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "coveralls"]
    ]
  end
end
