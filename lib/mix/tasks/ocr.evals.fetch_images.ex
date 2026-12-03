defmodule Mix.Tasks.Ocr.Evals.FetchImages do
  @shortdoc "Download the eval page images the browser benches read"
  @moduledoc """
  Fill `evals/images/` (each eval page at 2000 px on the long side) from the
  pages' IIIF image services. The images aren't in git (they're the holding
  institutions'); the browser benches (`browser_worker/bench/`) and a few
  tests read them, native evals fetch from IIIF themselves.

      mix ocr.evals.fetch_images                  # every missing image
      mix ocr.evals.fetch_images --only zh_,ja_   # some categories
      mix ocr.evals.fetch_images --ids ID1,ID2    # some pages
      mix ocr.evals.fetch_images --force          # re-download all
  """
  use Mix.Task

  @impl true
  def run(args) do
    # no app (and no database): just the eval set on disk and Req, so CI can
    # run it before the test database exists
    Mix.Task.run("app.config")
    Application.ensure_all_started([:req, :logger])

    {opts, _, _} =
      OptionParser.parse(args, strict: [only: :string, ids: :string, force: :boolean])

    list = fn key -> if opts[key], do: String.split(opts[key], ",", trim: true), else: [] end

    r =
      GlamScribe.Evals.fetch_images(
        only: list.(:only),
        ids: list.(:ids),
        force: opts[:force] || false
      )

    for {id, reason} <- r.failed,
        do: Mix.shell().error("could not fetch #{id}: #{inspect(reason)}")

    Mix.shell().info(
      "eval images: #{r.fetched} downloaded, #{r.present} already present, #{length(r.failed)} failed"
    )
  end
end
