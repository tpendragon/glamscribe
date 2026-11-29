defmodule Mix.Tasks.Ocr.CleanPageData do
  @shortdoc "Sanitise stored page regions/stats and contributions (--dry-run to only count)"
  @moduledoc """
  One-off cleanup of rows stored before volunteer submissions were
  validated: applies the submission rules (`OcrRunner.Volunteer.Region`,
  `OcrRunner.Volunteer.Provenance`) best-effort to every page's `regions`
  and `stats` and every contribution's `regions` and `provenance`, so bad
  values can't break the reader or the dataset. See
  `OcrRunner.PageData.clean_stored/1`.

      mix ocr.clean_page_data            # rewrite rows that change
      mix ocr.clean_page_data --dry-run  # only count them
  """
  use Mix.Task

  @impl true
  def run(args) do
    {opts, _, invalid} = OptionParser.parse(args, strict: [dry_run: :boolean, batch: :integer])
    if invalid != [], do: Mix.raise("unknown options: #{inspect(invalid)}")

    Mix.Task.run("app.start")
    r = OcrRunner.PageData.clean_stored(opts)
    verb = if opts[:dry_run], do: "would change", else: "changed"
    Mix.shell().info("#{verb} #{r.pages} pages and #{r.contributions} contributions")
    r
  end
end
