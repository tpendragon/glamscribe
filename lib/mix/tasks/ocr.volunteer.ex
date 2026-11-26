defmodule Mix.Tasks.Ocr.Volunteer do
  @shortdoc "Process pages for a remote coordinator (distributed OCR)"
  @moduledoc """
      mix ocr.volunteer --server URL --token TOKEN [--pipeline auto] [--item ID] [--max N] [--once]

  Leases pages from the coordinator, OCRs them with the local models, and
  posts the results. `--once` stops when there's no work. The token can
  also come from `OCR_VOLUNTEER_TOKEN`.
  """
  use Mix.Task

  @switches [
    server: :string,
    token: :string,
    pipeline: :string,
    item: :string,
    max: :integer,
    once: :boolean
  ]

  @impl true
  def run(argv) do
    opts = parse_args(argv)
    Mix.Task.run("app.start")

    case OcrRunner.Volunteer.Client.run(opts) do
      {:ok, n} -> Mix.shell().info("done: #{n} page(s)")
      {:error, e} -> Mix.raise("volunteer failed: #{inspect(e)}")
    end
  end

  @doc false
  def parse_args(argv) do
    case OptionParser.parse(argv, strict: @switches) do
      {o, [], []} ->
        token = o[:token] || System.get_env("OCR_VOLUNTEER_TOKEN")
        unless o[:server] && token, do: Mix.raise("--server and --token are required")

        [
          server: o[:server],
          token: token,
          pipeline: o[:pipeline],
          item_id: o[:item],
          max_pages: o[:max] || :infinity,
          once: o[:once] || false
        ]

      {_, _, bad} ->
        Mix.raise("unknown or invalid options: #{inspect(bad)}")
    end
  end
end
