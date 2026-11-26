defmodule OcrRunner.Models do
  @moduledoc """
  Registry of recognizer models and of *pipelines* (ordered escalation tiers).

  A pipeline is a list of model names; the first is tried on every region,
  and a region is re-run on the next tier only when `OcrRunner.Quality`
  flags the output. `mode: :page` models get the whole page (they do their
  own layout); `mode: :region` models get one cropped layout region.
  """

  @generic_prompt """
  Transcribe all of the text in this image exactly as written, in natural reading order. \
  Preserve the original spelling, punctuation and line breaks. Do not translate, summarize, \
  correct or describe anything. Output only the transcription.\
  """

  defp generic_vlm(name, model, params_b) do
    %{
      name: name,
      backend: :ollama,
      model: model,
      mode: :region,
      params_b: params_b,
      prompt: @generic_prompt,
      prompts: %{table: @generic_prompt <> " Format tables as Markdown tables."},
      max_tokens: 3072,
      options: %{repeat_penalty: 1.05},
      think: false
    }
  end

  defp base_models do
    %{
      "glm-ocr" => %{
        name: "glm-ocr",
        backend: :ollama,
        model: "glm-ocr:latest",
        mode: :region,
        params_b: 0.9,
        prompt: "Text Recognition:",
        prompts: %{table: "Table Recognition:", formula: "Formula Recognition:"},
        max_tokens: 2048
      },
      "qwen35-4b" => generic_vlm("qwen35-4b", "qwen3.5:4b", 4),
      "qwen35-9b" => generic_vlm("qwen35-9b", "qwen3.5:9b", 9),
      "qwen38-27b" => generic_vlm("qwen38-27b", "qwen3.8:27b", 27),
      "gemma3-27b" => generic_vlm("gemma3-27b", "gemma3:27b", 27)
    }
  end

  @pipelines %{
    "glm" => ["glm-ocr"],
    "qwen35-4b" => ["qwen35-4b"],
    "qwen35-9b" => ["qwen35-9b"],
    "qwen38" => ["qwen38-27b"],
    "gemma27" => ["gemma3-27b"],
    "glm>qwen38" => ["glm-ocr", "qwen38-27b"]
  }

  def get(name) do
    Map.get(runtime_models(), name) || raise ArgumentError, "unknown model #{name}"
  end

  def all, do: runtime_models()

  def pipeline(name) do
    tiers =
      Map.get(Map.merge(@pipelines, Application.get_env(:ocr_runner, :pipelines, %{})), name) ||
        raise ArgumentError, "unknown pipeline #{name}"

    Enum.map(tiers, &get/1)
  end

  def pipelines, do: Map.merge(@pipelines, Application.get_env(:ocr_runner, :pipelines, %{}))

  def prompt(spec, task), do: get_in(spec, [:prompts, task]) || spec.prompt

  # Allow config/runtime overrides (e.g. pointing a model at a cloud vLLM URL).
  defp runtime_models do
    overrides = Application.get_env(:ocr_runner, :models, %{})

    Map.merge(base_models(), overrides, fn _k, base, over -> Map.merge(base, over) end)
  end
end
