defmodule Mix.Tasks.Ocr.Ingest do
  @shortdoc "Ingest items and enqueue OCR: mix ocr.ingest URL_OR_UUID... [--pipeline glm] [--pages 0-9]"
  @moduledoc """
  Inserts items/pages and Oban jobs without starting the web server. A
  running `mix phx.server` (or any node with Oban queues enabled) processes
  the jobs.
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, inputs, _} = OptionParser.parse(args, strict: [pipeline: :string, pages: :string])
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

    pages =
      case opts[:pages] do
        nil ->
          nil

        spec ->
          spec
          |> String.split(",")
          |> Enum.flat_map(fn part ->
            case String.split(part, "-") do
              [a, b] -> Enum.to_list(String.to_integer(a)..String.to_integer(b))
              [a] -> [String.to_integer(a)]
            end
          end)
      end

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
