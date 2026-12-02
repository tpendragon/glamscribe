defmodule GlamScribe.Layout do
  @moduledoc """
  Layout detection (PP-DocLayoutV3): regions with bounding boxes and a
  predicted reading order.

  The detector is in-process ONNX (`GlamScribe.LayoutModel`, which needs
  `model_server/models/pp_doclayout_v3.onnx`:
  `model_server/scripts/export_layout_onnx.py` or
  `mix ocr.fetch_models page-models`). Tests swap in their own with
  `config :glam_scribe, :layout_detector, Module` (`detect/2`, `available?/0`).
  """

  defp detector, do: Application.get_env(:glam_scribe, :layout_detector, GlamScribe.LayoutModel)

  @doc "Whether the layout model is installed."
  def available?, do: detector().available?()

  @doc """
  Detect regions on a (working-size) image binary. Options: `:order`
  ("model" | "xycut") and `:direction` (for xycut).
  Returns `{:ok, %{width, height, model, elapsed_ms, regions: [%{bbox, label, score, order}]}}`.
  """
  def detect(image, opts \\ []),
    do: detector().detect(image, Keyword.take(opts, [:order, :direction]))

  # Labels whose content we transcribe. Everything else (images, figures,
  # seals, decorations) is kept as a region for segmentation but not OCR'd.
  @text_labels ~w(text vertical_text title doc_title paragraph_title heading caption table
                  formula header footer page_number number footnote aside_text reference
                  reference_content toc algorithm abstract content figure_title)

  def text_label?(label), do: label in @text_labels

  @doc "Prompt type for a region label."
  def task_for(label) do
    cond do
      label == "table" -> :table
      label in ~w(formula display_formula) -> :formula
      true -> :text
    end
  end
end
