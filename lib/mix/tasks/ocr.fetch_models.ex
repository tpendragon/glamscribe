defmodule Mix.Tasks.Ocr.FetchModels do
  @shortdoc "Download and verify model weights (GGUF for native/llama/serve, page models)"
  @moduledoc """
      mix ocr.fetch_models                  # everything in native/llama/weights.json
      mix ocr.fetch_models chandra2-q8      # one preset (plus its projector)
      mix ocr.fetch_models page-models      # router, script and layout models for workers
      mix ocr.fetch_models --list
      mix ocr.fetch_models page-models --root priv/data   # into another tree

  GGUF files land in native/gguf/; page models in router/model/ and
  model_server/models/ (from tpendragon/ocr-runner-page-models, at the
  commit the manifest pins), for command-line volunteers and the benches.
  Every file is checked against the pinned SHA-256.

  `--root DIR` puts the `dest` entries (page models) under DIR instead of the
  repo root.
  """
  use Mix.Task
  alias GlamScribe.Weights

  @impl true
  def run(argv) do
    {opts, names, _} = OptionParser.parse(argv, strict: [list: :boolean, root: :string])
    Mix.Task.run("app.config")
    if root = opts[:root], do: Application.put_env(:glam_scribe, :weights_root, Path.expand(root))
    Application.ensure_all_started([:req, :logger])
    entries = Weights.select(Weights.manifest(), names)

    cond do
      opts[:list] ->
        for {file, e} <- entries,
            do:
              Mix.shell().info(
                "#{e["group"]}\t#{file}\t#{div(e["size"], 1_000_000)} MB\t#{e["repo"]}"
              )

      entries == [] ->
        Mix.raise("no weights match #{inspect(names)}; see --list")

      true ->
        case Weights.fetch(entries) do
          :ok -> Mix.shell().info("all #{length(entries)} file(s) verified")
          {:error, errs} -> Mix.raise("failed: #{inspect(errs)}")
        end
    end
  end
end
