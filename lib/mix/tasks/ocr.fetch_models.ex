defmodule Mix.Tasks.Ocr.FetchModels do
  @shortdoc "Download and verify model weights (GGUF for bin/llama, page models)"
  @moduledoc """
      mix ocr.fetch_models                  # everything in llama/weights.json
      mix ocr.fetch_models chandra2-q8      # one preset (plus its projector)
      mix ocr.fetch_models page-models      # router, script and layout models for workers
      mix ocr.fetch_models --list

  GGUF files land in gguf/; page models in router/model/ and
  model_server/models/ (from tpendragon/ocr-runner-page-models), where the
  coordinator serves them at /models/router/ and /models/layout/. Every file
  is checked against the pinned SHA-256.
  """
  use Mix.Task
  alias OcrRunner.Weights

  @impl true
  def run(argv) do
    {opts, names, _} = OptionParser.parse(argv, strict: [list: :boolean])
    Mix.Task.run("app.config")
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
