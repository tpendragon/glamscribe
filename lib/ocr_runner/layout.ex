defmodule OcrRunner.Layout do
  @moduledoc """
  Layout detection (PP-DocLayoutV3): regions with bounding boxes and a
  predicted reading order.

  Two backends return the same map:

    * `:ortex` -- in-process ONNX (`OcrRunner.LayoutModel`); needs
      `model_server/models/pp_doclayout_v3.onnx`
      (`model_server/scripts/export_layout_onnx.py`)
    * `:http` -- the Python layout service (`model_server/`, `/layout`)

  Set `config :ocr_runner, layout_backend: :ortex | :http`. Unset, it uses
  `:ortex` when the ONNX file exists and `:http` otherwise.
  """

  def url, do: Application.get_env(:ocr_runner, :layout_url, "http://localhost:8765")

  def backend do
    case Application.get_env(:ocr_runner, :layout_backend) do
      nil -> if OcrRunner.LayoutModel.available?(), do: :ortex, else: :http
      backend -> backend
    end
  end

  @doc """
  Detect regions on a (working-size) image binary. Options: `:order`
  ("model" | "xycut") and `:direction` (for xycut).
  Returns `{:ok, %{width, height, model, elapsed_ms, regions: [%{bbox, label, score, order}]}}`.
  """
  def detect(image, opts \\ []) do
    case backend() do
      :ortex -> OcrRunner.LayoutModel.detect(image, Keyword.take(opts, [:order, :direction]))
      :http -> detect_http(image, opts)
    end
  end

  @doc false
  def detect_http(image, opts \\ []) do
    params = Keyword.take(opts, [:order, :direction])

    case Req.post(url() <> "/layout",
           form_multipart: [image: {image, filename: "page.jpg", content_type: "image/jpeg"}],
           params: params,
           receive_timeout: 300_000,
           retry: :transient
         ) do
      {:ok, %{status: 200, body: body}} ->
        {:ok,
         %{
           width: body["width"],
           height: body["height"],
           model: body["model"],
           elapsed_ms: body["elapsed_ms"],
           regions:
             body["regions"]
             |> Enum.with_index()
             |> Enum.map(fn {r, i} ->
               %{
                 bbox: r["bbox"],
                 label: r["label"],
                 score: r["score"],
                 order: r["order"] || i
               }
             end)
             |> Enum.sort_by(& &1.order)
         }}

      {:ok, %{status: s, body: b}} ->
        {:error, {:layout_http, s, b}}

      {:error, e} ->
        {:error, e}
    end
  end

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
