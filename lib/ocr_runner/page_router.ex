defmodule OcrRunner.PageRouter do
  @moduledoc """
  Per-page model routing.

  1. `classify/1` — the tiny ONNX page classifier (`router/`, served by
     model_server `/route`, ~30 ms/page): material, layout, has_text,
     orientation, and a (weak) script guess.
  2. Script is taken from the catalog language when known (strong, cheap);
     the classifier's script guess is only a fallback.
  3. `choose/1` — a routing table built from the eval matrix
     (docs/FINDINGS.md, 2026-11-25): the cheapest pipeline that is near-best
     for that kind of page.
  """

  alias OcrRunner.{IIIF, Layout}

  @doc "Run the page classifier on an image binary."
  def classify(image) do
    case Req.post(Layout.url() <> "/route",
           form_multipart: [image: {image, filename: "page.jpg", content_type: "image/jpeg"}],
           receive_timeout: 60_000,
           retry: :transient
         ) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: s, body: b}} -> {:error, {:route_http, s, b}}
      {:error, e} -> {:error, e}
    end
  end

  @doc """
  Decide the pipeline for a page (`%{image_service, ...}` plus optional
  `expected_scripts` hint from catalog language). Returns
  `{:ok, %{pipeline, rotate, scripts, material, layout, has_text, reason}}`.
  """
  def route(page) do
    with {:ok, img} <- IIIF.fetch_image(IIIF.image_url(page.image_service, 512)),
         {:ok, c} <- classify(img) do
      scripts = resolve_scripts(page[:expected_scripts], c["scripts"])

      attrs = %{
        scripts: scripts,
        material: c["material"],
        material_p: c["material_p"],
        layout: c["layout"],
        has_text: c["has_text"],
        # don't trust orientation for Hebrew (router caveat), and check hinted scripts too
        rotate: if(:hebrew in scripts, do: 0, else: c["rotate"] || 0)
      }

      {pipeline, reason} = choose(attrs)
      {:ok, Map.merge(attrs, %{pipeline: pipeline, reason: reason})}
    end
  end

  @doc "Catalog-language scripts win; otherwise the classifier's guess."
  def resolve_scripts(hint, _classifier) when is_list(hint) and hint != [], do: hint

  def resolve_scripts(_, classifier) do
    classifier
    |> List.wrap()
    |> Enum.reject(&(&1 == "none"))
    |> Enum.map(&String.to_existing_atom/1)
  end

  @handwritten ~w(handwritten_modern mixed_form manuscript_premodern)

  @doc """
  Routing table. Returns `{pipeline, reason}`. Evidence (cer_w, eval set):
  nemotron page mode best on print (0.004–0.07, ~5 s/page); LightOnOCR-3-4B
  best on typescript/handwriting/manuscripts/tables; OvisOCR3 best on CJK;
  qwen4b→chandra best on Urdu/Arabic print; Genizah Qwen best on Hebrew mss.
  """
  def choose(%{has_text: false}), do: {"none", "no text detected"}
  def choose(%{layout: "image_only"}), do: {"none", "image only"}

  def choose(%{scripts: s} = a) when is_list(s) do
    cond do
      :hebrew in s and a.material in @handwritten -> {"genizah-v21b", "Hebrew manuscript"}
      :hebrew in s -> {"genizah-v22a", "Hebrew print/documentary"}
      :han in s or :kana in s -> {"ovis", "CJK"}
      :arabic in s and a.material in @handwritten -> {"lighton4b", "Arabic-script manuscript"}
      :arabic in s -> {"qwen35-4b>chandra", "Arabic-script print"}
      a.layout == "table_or_toc" -> {"lighton4b", "table/TOC"}
      a.material in ["typewritten" | @handwritten] -> {"lighton4b", "#{a.material}"}
      a.material == "printed" and a.layout == "complex" -> {"nemotron", "printed, complex layout"}
      a.material == "printed" -> {"nemotron-page", "printed"}
      true -> {"lighton4b", "fallback"}
    end
  end
end
