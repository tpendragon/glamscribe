defmodule Mix.Tasks.Ocr.Ingest do
  @shortdoc "Ingest items and enqueue OCR: mix ocr.ingest URL_OR_UUID... [--pipeline glm] [--pages 0-9]"
  @moduledoc """
  Inserts items/pages and Oban jobs without starting the web server. A
  running `mix phx.server` (or any node with Oban queues enabled) processes
  the jobs.
  """
  use Mix.Task

  @switches [pipeline: :string, pages: :string]

  @doc "Parse CLI args (pure). Raises Mix.Error on unknown flags or missing inputs."
  def parse_args(args) do
    case OptionParser.parse(args, strict: @switches) do
      {_opts, _inputs, [_ | _] = invalid} ->
        Mix.raise("unknown or invalid option(s): #{inspect(invalid)}")

      {_opts, [], []} ->
        Mix.raise("usage: mix ocr.ingest URL_OR_UUID... [--pipeline P] [--pages 0-9,12]")

      {opts, inputs, []} ->
        {Keyword.put(opts, :pages, parse_pages(opts[:pages])), inputs}
    end
  end

  @doc ~S'Parse a page spec like "0-9,12" into a list of canvas indexes (nil passes through).'
  def parse_pages(nil), do: nil

  def parse_pages(spec) do
    spec
    |> String.split(",", trim: true)
    |> Enum.flat_map(fn part ->
      case part |> String.trim() |> String.split("-") do
        [a, b] -> Enum.to_list(String.to_integer(a)..String.to_integer(b))
        [a] -> [String.to_integer(a)]
      end
    end)
  end

  @impl true
  def run(args) do
    {opts, inputs} = parse_args(args)
    Mix.Task.run("app.config")
    Logger.configure(level: :info)

    {:ok, _} =
      Application.ensure_all_started([:ecto_sql, :ecto_sqlite3, :req, :phoenix_pubsub, :oban])

    {:ok, _} = OcrRunner.Repo.start_link()
    {:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: OcrRunner.PubSub)

    {:ok, _} =
      Oban.start_link(
        Keyword.merge(Application.fetch_env!(:ocr_runner, Oban), queues: false, plugins: false)
      )

    pages = opts[:pages]

    for input <- inputs do
      case OcrRunner.Library.ingest(input, pipeline: opts[:pipeline], pages: pages) do
        {:ok, item} ->
          Mix.shell().info(
            "queued #{item.id} \"#{item.label}\" (#{item.page_count} pages, pipeline=#{item.pipeline})"
          )

        {:error, e} ->
          Mix.shell().error("failed #{input}: #{inspect(e)}")
      end
    end
  end
end
