defmodule Mix.Tasks.Ocr.Volunteer do
  @shortdoc "Process pages for a remote coordinator (distributed OCR)"
  @moduledoc """
      mix ocr.volunteer --server URL --token TOKEN [--pipelines a,b] [--item ID] [--max N] [--once]
                        [--institution princeton.edu [--institution yale.edu ...]]

  Leases work from the coordinator: pages to sort with the local page
  picker, and pages routed to a pipeline this machine hosts, which it OCRs
  with the local models and posts back. `--pipelines` says what we host
  (default: every pipeline whose models are present; with OCR_RUNTIME=gguf,
  the ones whose GGUF weights are downloaded). `--once` stops when there's
  no work. The token can also come from `OCR_VOLUNTEER_TOKEN`.

  `--institution DOMAIN` (repeatable) only takes pages from those
  institutions' items (e.g. `princeton.edu`), still in queue order; without
  it, anything. Domains the coordinator doesn't know are ignored, so naming
  none of its institutions means no work.

  Pages for pipelines that don't run in a browser only go to command-line
  tokens: issued by an admin on `/admin` (or configured with
  `OCR_VOLUNTEER_TOKENS`). A self-registered `/contribute` token only gets
  browser pipelines' pages, so this task would mostly sort.
  """
  use Mix.Task

  @switches [
    server: :string,
    token: :string,
    pipelines: :string,
    item: :string,
    max: :integer,
    once: :boolean,
    institution: :keep
  ]

  @impl true
  def run(argv) do
    opts = parse_args(argv)
    Mix.Task.run("app.start")

    # models the coordinator hosts (layout ONNX); GGUF weights come from
    # `mix ocr.fetch_models`
    case GlamScribe.Volunteer.Client.ensure_models(opts) do
      :ok -> :ok
      {:error, e} -> Mix.shell().error("could not fetch the layout model: #{inspect(e)}")
    end

    case GlamScribe.Volunteer.Client.run(opts) do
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
          pipelines: o[:pipelines] && String.split(o[:pipelines], ",", trim: true),
          item_id: o[:item],
          max_pages: o[:max] || :infinity,
          once: o[:once] || false,
          institutions: Keyword.get_values(o, :institution)
        ]

      {_, _, bad} ->
        Mix.raise("unknown or invalid options: #{inspect(bad)}")
    end
  end
end
