defmodule Mix.Tasks.Ocr.Evals.ImportBrowser do
  @shortdoc "Import browser OCR bench results as an eval run"
  @moduledoc """
  Import `browser_worker/bench/bench_ocr.mjs` results as a finished eval run, so the
  browser model shows in the evals matrix and counts as routing evidence.

      mix ocr.evals.import_browser --pipeline browser-lighton3-1b --read page:1540 \\
        browser_worker/results/ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_full50.json

  `--read` is `mode:max_side[:page_max_side[:max_pixels]]`, as the route's
  read options (`regions:1540:1024`, `page:1540:0:1200000`); `--max-new-tokens N`
  adds the output-token limit the bench ran with (`MAX_NEW`). Several files for
  the same model and settings may be given; later files win per page.
  `--all` imports the benches behind the current browser routes
  (`GlamScribe.RoutingPolicy.browser_benches/0`).
  """
  use Mix.Task

  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    {opts, files, _} =
      OptionParser.parse(args,
        strict: [
          pipeline: :string,
          read: :string,
          notes: :string,
          all: :boolean,
          max_new_tokens: :integer
        ]
      )

    benches =
      if opts[:all],
        do: GlamScribe.RoutingPolicy.browser_benches(),
        else: [
          %{
            pipeline: opts[:pipeline],
            read: with_tokens(parse_read(opts[:read]), opts[:max_new_tokens]),
            files: files
          }
        ]

    for b <- benches do
      unless b.pipeline && b.read && b.files != [],
        do: Mix.raise("need --pipeline, --read and at least one results file (or --all)")

      {:ok, run, results} =
        GlamScribe.Evals.import_browser(b.files, b.pipeline, b.read, Keyword.take(opts, [:notes]))

      Mix.shell().info(
        "run ##{run.id} #{b.pipeline} #{inspect(b.read)}: #{length(results)} pages, cer_w #{run.summary["overall"]["cer_w"]}"
      )
    end
  end

  @doc false
  def with_tokens(nil, _), do: nil
  def with_tokens(read, nil), do: read
  def with_tokens(read, n), do: Map.put(read, "max_new_tokens", n)

  @doc false
  def parse_read(nil), do: nil

  def parse_read(s) do
    [mode, px | rest] = String.split(s, ":")
    read = %{"mode" => mode, "max_side" => String.to_integer(px)}

    case rest do
      [page_px | more] when page_px not in ["", "0"] ->
        Map.put(read, "page_max_side", String.to_integer(page_px)) |> put_pixels(more)

      [_ | more] ->
        put_pixels(read, more)

      [] ->
        read
    end
  end

  defp put_pixels(read, [px | _]) when px != "",
    do: Map.put(read, "max_pixels", String.to_integer(px))

  defp put_pixels(read, _), do: read
end
