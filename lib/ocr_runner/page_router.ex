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

  @doc """
  The model step: the page classifier on the 512 px image, then on the
  1600 px image the crop script model (when `router/model/script_crops.onnx`
  is installed; its scripts and rotation replace the page classifier's,
  `merge_script/2`) and PP-DocLayoutV3, which tells tables from tables of
  contents (`merge_layout/2`).
  """
  def classify_page(page) do
    case raw_page(page) do
      {:ok, raw} ->
        OcrRunner.RawClassification.classify(raw)

      # the model server's /route decodes the page classifier itself
      {:error, :router_on_http} ->
        with {:ok, img} <- IIIF.fetch_image(IIIF.image_url(page.image_service, 512)),
             {:ok, c} <- classify_http(img) do
          {:ok, OcrRunner.RawClassification.refine(c, refine_raw(page))}
        end

      error ->
        error
    end
  end

  @doc """
  Run the routing models on a page and return their raw outputs
  (`OcrRunner.RawClassification`'s input): what the command-line worker
  sends, and what `classify_page/1` decides from. `{:error, :router_on_http}`
  when the page classifier runs on the model server instead.
  """
  def raw_page(page) do
    with :ortex <- Application.get_env(:ocr_runner, :router_backend, :ortex),
         {:ok, img} <- IIIF.fetch_image(IIIF.image_url(page.image_service, 512)),
         {:ok, heads} <- OcrRunner.RouterModel.raw(img) do
      {:ok,
       page |> refine_raw() |> Map.merge(%{"v" => 1, "page" => Map.delete(heads, "elapsed_ms")})}
    else
      :http -> {:error, :router_on_http}
      error -> error
    end
  end

  # the script model's windows and the layout regions on the 1600 px image,
  # as a volunteer would send them (each optional)
  defp refine_raw(page) do
    script? = OcrRunner.ScriptModel.available?()
    layout? = Layout.backend() == :http or OcrRunner.LayoutModel.available?()

    with true <- script? or layout?,
         {:ok, img} <- IIIF.fetch_image(IIIF.image_url(page.image_service, 1600)) do
      %{}
      |> put_ok(
        "script",
        script? && OcrRunner.ScriptModel.raw(img),
        &Map.delete(&1, "elapsed_ms")
      )
      |> put_ok(
        "layout",
        layout? && Layout.detect(img),
        &OcrRunner.RawClassification.layout_map/1
      )
    else
      _ -> %{}
    end
  end

  defp put_ok(m, key, {:ok, x}, f), do: Map.put(m, key, f.(x))
  defp put_ok(m, _key, _, _f), do: m

  @doc """
  Add PP-DocLayoutV3's table/TOC call (`OcrRunner.TableKind`) to a
  classification as `"table_kind"` (`"table"`, `"toc"` or nil). `decide/4`
  treats a table or TOC found this way as `table_or_toc` layout even when the
  page classifier missed it (it called both Spanish table pages "simple").
  """
  def merge_layout(c, layout),
    do: Map.put(c, "table_kind", OcrRunner.TableKind.from_layout(layout))

  @doc """
  Combine the page classifier's output with the crop script model's. The crop
  model reads the page at 1600 px and is better at script (38/40 vs 29/40 on
  the router answer key, 8/8 vs 0/8 on Chinese tables) and at orientation
  (205/216 vs 179/216 on rotated eval pages, Hebrew included), so its scripts
  and rotation win whenever it found text; the page classifier keeps material,
  layout and has_text. When the crop model saw no text, the page classifier's
  answer stands. See router/SCRIPT_MODEL.md.
  """
  def merge_script(c, %{"has_text" => true} = s) do
    Map.merge(c, %{
      "scripts" => s["scripts"],
      "rotate" => s["rotate"],
      "rotate_source" => "script_model",
      "script_model" => Map.take(s, ~w(shares orientation orientation_votes text_windows))
    })
  end

  def merge_script(c, _no_text), do: c

  @doc """
  The decision step: classifier output (string keys, as `classify/1` or a
  volunteer's browser returns it) + catalog script hints -> route. No model
  runs here, so a coordinator can apply it to a classification a volunteer
  submitted. The route names one pipeline; whoever reads the page runs
  exactly that (in their runtime: MLX or GGUF), never a stand-in.
  """
  def decide(c, expected_scripts, profile \\ :fast, language \\ nil) do
    scripts = resolve_scripts(expected_scripts, c["scripts"])

    table_kind = if c["table_kind"] in ["table", "toc"], do: c["table_kind"]

    attrs = %{
      scripts: scripts,
      language: language,
      material: c["material"],
      material_p: c["material_p"],
      # a table or TOC found by PP-DocLayoutV3 counts even if the page classifier missed it
      layout: if(table_kind, do: "table_or_toc", else: c["layout"]),
      table_kind: table_kind,
      has_text: c["has_text"],
      rotate: rotation(c, scripts)
    }

    # canonical pipeline name; whoever runs it maps it to their runtime
    # (`OcrRunner.Models.for_runtime/1`), since a coordinator's config says
    # nothing about a volunteer's machine
    {pipeline, reason} = choose(attrs, profile)
    route = Map.merge(attrs, %{pipeline: pipeline, reason: reason})

    case read_options(attrs, pipeline) do
      nil -> route
      read -> Map.put(route, :read, read)
    end
  end

  @doc """
  How a browser reads a page routed to a browser pipeline:
  `%{max_side: px, mode: "page" | "regions"}`, or nil for other pipelines
  (their spec in `OcrRunner.Models` decides). See `browser/1`.
  """
  def read_options(attrs, "browser-" <> _),
    do: with({_, _, read} <- browser(attrs), do: read)

  def read_options(_, _), do: nil

  # The page classifier's orientation isn't trusted on Hebrew (upright Hebrew
  # reads as 180; checked against hinted scripts too). The crop script model's
  # is (held-out upright pages: 389/390 kept upright), so its rotation stands.
  defp rotation(%{"rotate_source" => "script_model"} = c, _scripts),
    do: normalize_rotate(c["rotate"])

  defp rotation(c, scripts),
    do: if(:hebrew in scripts, do: 0, else: normalize_rotate(c["rotate"]))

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
    typescript, tables, manuscripts; OvisOCR3 for CJK and Chinese tables of
    contents; Chandra 2 for Chinese tables; Tesseract for Hebrew print).
  * `:accurate` — Chandra-2 whole page wherever it is best (most categories,
    12–33 s/page), keeping specialists where they win.
  """
  def choose(attrs, profile \\ :fast)
  def choose(%{has_text: false}, _), do: {"none", "no text detected"}
  def choose(%{layout: "image_only"}, _), do: {"none", "image only"}

  # Volunteers: the accurate table, except where a browser model is within
  # ~0.01 cer_w of it (browser/1).
  def choose(a, :volunteer) do
    case browser(a) do
      {pipeline, reason, _read} -> {pipeline, reason}
      nil -> choose(a, :accurate)
    end
  end

  def choose(%{scripts: s} = a, profile) when is_list(s) do
    acc = profile == :accurate
    hw = a.material in ["handwritten_modern", "mixed_form"]
    ms = a.material == "manuscript_premodern"

    cond do
      :hebrew in s and (ms or hw) ->
        {"genizah-v21b", "Hebrew manuscript"}

      :hebrew in s ->
        if acc, do: {"chandra-page", "Hebrew print"}, else: {"tesseract", "Hebrew print"}

      chinese_table?(a) ->
        {"chandra-page", "Chinese table"}

      :han in s and a.layout == "table_or_toc" ->
        {"ovis", "Chinese table of contents"}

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

  @doc """
  Where a browser can read a page about as well as the accurate pick:
  `{pipeline, reason, read}` or nil. LightOnOCR-3 1B q4 in Chromium (4B for
  woodblock; Chandra 2 q4 for Hebrew print, which misses the ~0.01 bar but
  is the best a browser does there: LightOn 0.135, Tesseract.js 0.073);
  evidence is cer_w on the 50-page eval set vs the accurate pick
  (browser_worker/FINDINGS.md, 2026-11-27). Categories have 2 pages each,
  so these are indicative.

  | pages                         | read             | browser | accurate |
  |-------------------------------|------------------|---------|----------|
  | English print, pamphlets      | 1024 px page     | 0.025   | 0.027    |
  | Spanish print, ephemera       | 1540 px page     | 0.014   | 0.024    |
  | Spanish posters               | 1540 px page     | 0.088   | 0.357    |
  | Spanish tables                | 1540 px page     | 0.031   | 0.026    |
  | Russian / Cyrillic print      | 1540 px page     | 0.012   | 0.022    |
  | Greek print                   | 1540 px regions  | 0.037   | 0.055    |
  | Latin medieval manuscripts    | 1540 px page     | 0.158   | 0.157    |
  | Japanese woodblock (4B)       | 1024 px page     | 0.104   | 0.134    |
  | Chinese tables (4B)           | 1024 px page     | 0.024   | 0.028    |
  | Hebrew print (Chandra 2)      | 1.2 MP page      | 0.054   | 0.033    |

  Chinese tables of contents stay off the browser: Ovis 0.023, the 4B 0.052
  (8 table / 2 TOC pages; tables and TOCs are told apart by PP-DocLayoutV3,
  `OcrRunner.TableKind`).

  1024 px loses Cyrillic, tables and manuscripts (Russian 0.479); 1540 px
  loses some English print and Greek. Region mode (`mode: "regions"`, layout
  regions read one by one) is best on Greek (0.037; whole page 0.043 at
  1024 px, which is its `page_max_side` fallback) and typescript (0.054 vs
  0.118, still short of 0.021). With crop areas capped at ~1 MP it peaks at
  ~10 GB (18.7 GB uncapped: the WASM heap keeps its high-water mark).
  """
  def browser(%{scripts: scripts, material: material, layout: layout} = a) do
    table = layout == "table_or_toc"
    lang = a[:language]
    page = fn px -> %{max_side: px, mode: "page"} end
    # crops up to `px` (area capped at ~1 MP in the browser); a whole-page
    # fallback (no layout, rotated page, no text regions) at `page_px`
    regions = fn px, page_px -> %{max_side: px, mode: "regions", page_max_side: page_px} end
    pipeline = "browser-lighton3-1b"

    cond do
      scripts == [:latin] and material == "printed" and not table and english?(lang) ->
        {pipeline, "English print (LightOn 3 1B in a browser)", page.(1024)}

      scripts == [:latin] and material == "printed" and spanish?(lang) ->
        {pipeline, "Spanish print#{if table, do: " table"} (LightOn 3 1B in a browser, 1540 px)",
         page.(1540)}

      only?(scripts, :cyrillic) and material == "printed" and not table ->
        {pipeline, "Cyrillic print (LightOn 3 1B in a browser, 1540 px)", page.(1540)}

      only?(scripts, :greek) and material == "printed" and not table ->
        {pipeline, "Greek print (LightOn 3 1B in a browser, region by region)",
         regions.(1540, 1024)}

      scripts == [:latin] and material == "manuscript_premodern" and latin?(lang) ->
        {pipeline, "Latin manuscript (LightOn 3 1B in a browser, 1540 px)", page.(1540)}

      # Chandra 2 (~15 GB, opt-in): the whole page with its area capped at
      # 1.2 MP (~1350 px on a tall page); 1.45 MP passes 20 GB
      only?(scripts, :hebrew) and material == "printed" and not table ->
        {"browser-chandra2", "Hebrew print (Chandra 2 in a browser)",
         %{max_side: 1540, max_pixels: 1_200_000, mode: "page"}}

      # the 4B: only volunteers with big machines opt in (~18 GB)
      chinese_table?(a) ->
        {"browser-lighton3-4b", "Chinese table (LightOn 3 4B in a browser)", page.(1024)}

      Enum.any?(scripts, &(&1 in [:han, :kana])) and material == "woodblock" and not table ->
        {"browser-lighton3-4b", "Woodblock print (LightOn 3 4B in a browser)", page.(1024)}

      true ->
        nil
    end
  end

  def browser(_), do: nil

  @reason_words %{
    "printed" => "Print",
    "typewritten" => "Typescript",
    "handwritten_modern" => "Modern handwriting",
    "manuscript_premodern" => "Manuscript",
    "mixed_form" => "Form with handwriting",
    "woodblock" => "Woodblock print",
    "table/TOC" => "Table or table of contents",
    "CJK" => "Chinese/Japanese",
    "fallback" => "Unclassified",
    "no text detected" => "No text",
    "image only" => "Image only"
  }

  @doc """
  A route's reason in plain words for the interface. The routing table's own
  reasons for some cases are the classifier's labels ("manuscript_premodern",
  "table/TOC"); stored routes keep whatever they were given.

      iex> OcrRunner.PageRouter.describe_reason("manuscript_premodern")
      "Manuscript"
      iex> OcrRunner.PageRouter.describe_reason("Chinese table of contents")
      "Chinese table of contents"
  """
  def describe_reason(nil), do: "Unspecified"
  def describe_reason(r) when is_binary(r), do: Map.get(@reason_words, r, r)

  # Chinese (not Japanese) and a table, or table-or-TOC that PP-DocLayoutV3
  # couldn't call: on Chinese pages Ovis reads TOCs best (0.023) and tables
  # worst (0.081), the 4B / Chandra 2 the reverse (0.024 / 0.028 on tables,
  # 0.052 on TOCs). Tables are the likelier kind (2.6% vs 2.1% of sampled
  # pages), and the table pick costs less when wrong (0.037 vs 0.055 expected).
  defp chinese_table?(%{scripts: s, layout: "table_or_toc"} = a),
    do: :han in s and :kana not in s and a[:table_kind] != "toc"

  defp chinese_table?(_), do: false

  # the script, possibly alongside Latin (e.g. "Russian; English")
  defp only?(scripts, script), do: script in scripts and scripts -- [script, :latin] == []

  defp latin?(lang) when is_binary(lang), do: lang =~ ~r/\bLatin\b/i
  defp latin?(_), do: false

  defp english?(lang) when is_binary(lang), do: lang =~ ~r/\bEnglish\b/i
  defp english?(_), do: false

  defp spanish?(lang) when is_binary(lang), do: lang =~ ~r/\b(Spanish|Español)\b/i
  defp spanish?(_), do: false
end
