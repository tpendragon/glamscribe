defmodule OcrRunner.PageRouter do
  @moduledoc """
  Per-page model routing.

  1. `classify/1` — the tiny ONNX page classifier (`router/`, run in-process
     via Ortex, ~25 ms/page): material, layout, has_text,
     orientation, and a (weak) script guess.
  2. Script is taken from the catalog language when known (strong, cheap);
     the classifier's script guess is only a fallback.
  3. `choose/1` — a routing table built from the eval matrix
     (docs/FINDINGS.md, 2026-11-25): the cheapest pipeline that is near-best
     for that kind of page.
  """

  alias OcrRunner.{IIIF, Layout}

  @doc """
  Run the page classifier on an image binary. In-process ONNX by default
  (`OcrRunner.RouterModel`); set `config :ocr_runner, router_backend: :http`
  to use the model server's `/route` instead.
  """
  def classify(image) do
    case Application.get_env(:ocr_runner, :router_backend, :ortex) do
      :ortex -> OcrRunner.RouterModel.classify(image)
      :http -> classify_http(image)
    end
  end

  @doc false
  def classify_http(image) do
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
  def route(page, profile \\ :fast) do
    with {:ok, c} <- classify_page(page) do
      route = decide(c, page[:expected_scripts], profile)
      {:ok, %{route | pipeline: OcrRunner.Models.for_runtime(route.pipeline)}}
    end
  end

  @doc "Fetch a page's 512 px image and run the classifier on it (the model step)."
  def classify_page(page) do
    with {:ok, img} <- IIIF.fetch_image(IIIF.image_url(page.image_service, 512)) do
      classify(img)
    end
  end

  @doc """
  The decision step: classifier output (string keys, as `classify/1` or a
  volunteer's browser returns it) + catalog script hints -> route. No model
  runs here, so a coordinator can apply it to a classification a volunteer
  submitted. The route names one pipeline; whoever reads the page runs
  exactly that (in their runtime: MLX or GGUF), never a stand-in.
  """
  def decide(c, expected_scripts, profile \\ :fast, language \\ nil) do
    scripts = resolve_scripts(expected_scripts, c["scripts"])

    attrs = %{
      scripts: scripts,
      language: language,
      material: c["material"],
      material_p: c["material_p"],
      layout: c["layout"],
      has_text: c["has_text"],
      # don't trust orientation for Hebrew (router caveat), and check hinted scripts too
      rotate: if(:hebrew in scripts, do: 0, else: normalize_rotate(c["rotate"]))
    }

    # canonical pipeline name; whoever runs it maps it to their runtime
    # (`OcrRunner.Models.for_runtime/1`), since a coordinator's config says
    # nothing about a volunteer's machine
    {pipeline, reason} = choose(attrs, profile)
    Map.merge(attrs, %{pipeline: pipeline, reason: reason})
  end

  defp normalize_rotate(r) when r in [0, 90, 180, 270], do: r
  defp normalize_rotate(_), do: 0

  @doc "Catalog-language scripts win; otherwise the classifier's guess."
  def resolve_scripts(hint, _classifier) when is_list(hint) and hint != [], do: hint

  def resolve_scripts(_, classifier) do
    classifier
    |> List.wrap()
    |> Enum.reject(&(&1 == "none"))
    |> OcrRunner.Scripts.parse()
  end

  @doc """
  Routing table. Returns `{pipeline, reason}`. Evidence: per-category cer_w
  on the eval set (docs/FINDINGS.md, 2026-11-26).

  * `:fast` — smallest/fastest near-best pipeline per page type
    (Nemotron whole-page for print ~5 s; LightOnOCR-3-4B for handwriting,
    typescript, tables, manuscripts; OvisOCR3 for CJK; Tesseract for Hebrew print).
  * `:accurate` — Chandra-2 whole page wherever it is best (most categories,
    12–33 s/page), keeping specialists where they win.
  """
  def choose(attrs, profile \\ :fast)
  def choose(%{has_text: false}, _), do: {"none", "no text detected"}
  def choose(%{layout: "image_only"}, _), do: {"none", "image only"}

  # Volunteers: the accurate table, except where a fast browser model is
  # within ~0.01 CER of the best. Evidence (browser_worker/FINDINGS.md,
  # 2026-11-26, cer_w on the 50-page set, LightOnOCR-3 1B q4 in Chromium at
  # 1024 px vs the accurate pick, Chandra 2): English print 0.025 vs 0.014,
  # English pamphlets 0.001 vs 0.000, Spanish pamphlets 0.020 vs 0.025,
  # ephemera 0.015 vs 0.017, posters 0.173 vs 0.326; ~8-17 s a page in a
  # browser vs ~18-27 s for Chandra. Everything else (tables 0.25, Russian
  # 0.48 with runaway output, typescript, other scripts, manuscripts) stays
  # on the most accurate model.
  def choose(%{scripts: [:latin], material: "printed", layout: layout} = a, :volunteer)
      when layout != "table_or_toc" do
    if english?(a[:language]) or spanish?(a[:language]),
      do: {"browser-lighton3-1b", "English/Spanish print (LightOn 3 1B in a browser)"},
      else: choose(a, :accurate)
  end

  def choose(a, :volunteer), do: choose(a, :accurate)

  def choose(%{scripts: s} = a, profile) when is_list(s) do
    acc = profile == :accurate
    hw = a.material in ["handwritten_modern", "mixed_form"]
    ms = a.material == "manuscript_premodern"

    cond do
      :hebrew in s and (ms or hw) ->
        {"genizah-v21b", "Hebrew manuscript"}

      :hebrew in s ->
        if acc, do: {"chandra-page", "Hebrew print"}, else: {"tesseract", "Hebrew print"}

      :han in s or :kana in s ->
        {"ovis", "CJK"}

      :arabic in s and ms ->
        if acc,
          do: {"chandra-page", "Arabic-script manuscript"},
          else: {"lighton4b", "Arabic-script manuscript"}

      :arabic in s ->
        if acc,
          do: {"chandra-page", "Arabic-script print/typescript"},
          else: {"qwen35-4b>chandra", "Arabic-script print/typescript"}

      a.layout == "table_or_toc" ->
        {"lighton4b", "table/TOC"}

      a.material == "typewritten" ->
        {"lighton4b", "typewritten"}

      hw or ms ->
        if acc, do: {"chandra-page", a.material}, else: {"lighton4b", a.material}

      a.material == "printed" ->
        if acc, do: {"chandra-page", "printed"}, else: {"nemotron-page", "printed"}

      true ->
        if acc, do: {"chandra-page", "fallback"}, else: {"lighton4b", "fallback"}
    end
  end

  defp english?(lang) when is_binary(lang), do: lang =~ ~r/\bEnglish\b/i
  defp english?(_), do: false

  defp spanish?(lang) when is_binary(lang), do: lang =~ ~r/\b(Spanish|Español)\b/i
  defp spanish?(_), do: false
end
