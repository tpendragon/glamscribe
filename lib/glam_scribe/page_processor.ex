defmodule GlamScribe.PageProcessor do
  @moduledoc """
  OCR + segmentation for one page.

      layout (working-size image)  ->  regions in reading order
      for each text region:
        crop at full resolution from the IIIF server
        recognize with tier 1; if Quality flags it, retry with tier 2, ...
      assemble text in reading order

  Pure with respect to the database: returns a result map that callers
  persist (`GlamScribe.Library`) or score (`GlamScribe.Evals`).
  """

  require Logger
  alias GlamScribe.{IIIFImage, Layout, Models, Quality, Recognizer}

  @working_size 2000
  @crop_max 1600

  @type page :: %{
          required(:image_service) => String.t(),
          required(:width) => pos_integer(),
          required(:height) => pos_integer(),
          optional(:expected_scripts) => [atom()] | nil,
          optional(:direction) => String.t() | nil
        }

  def process(page, pipeline_name, opts \\ [])

  # "none": segmentation only (no text expected).
  def process(page, "none", opts) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, img} <- fetch_working(page),
         {:ok, layout} <- layout(img, page, opts) do
      regions =
        Enum.map(layout.regions, fn r ->
          Map.merge(r, %{
            bbox: to_page(r.bbox, layout, page),
            text: nil,
            model: nil,
            tier: nil,
            flags: [],
            attempts: []
          })
        end)

      {:ok,
       %{
         text: "",
         regions: regions,
         layout_model: layout.model,
         layout_ms: layout.elapsed_ms,
         elapsed_ms: System.monotonic_time(:millisecond) - t0,
         tiers_used: %{},
         flagged: 0,
         confidence: nil
       }}
    end
  end

  def process(page, pipeline_name, opts) do
    process_pipeline(page, pipeline_name, opts)
  catch
    {:page_model_failed, model, error} -> {:error, {:model_failed, model, error}}
  end

  defp process_pipeline(page, pipeline_name, opts) do
    tiers = Models.pipeline(pipeline_name)
    t0 = System.monotonic_time(:millisecond)

    with {:ok, img} <- fetch_working(page),
         {:ok, layout} <- layout(img, page, opts) do
      page_area = layout.width * layout.height

      regions =
        layout.regions
        |> Enum.map(fn r ->
          bbox = to_page(r.bbox, layout, page)
          [x1, y1, x2, y2] = r.bbox
          Map.merge(r, %{bbox: bbox, area: (x2 - x1) * (y2 - y1) / page_area})
        end)
        |> GlamScribe.Regions.dedupe()

      {page_text, ocr_regions} =
        case tiers do
          # A page-mode first tier (a model with its own detector) reads the
          # whole page; layout regions are kept for segmentation. If its output
          # is flagged, fall back to region-level recognition with the rest.
          [%{mode: :page} = spec | rest] ->
            # label "page" (not "text"): region-density checks like :sparse don't apply
            whole = %{bbox: [0, 0, page.width, page.height], label: "page", area: 1.0}
            attempt = run_tier(spec, 1, whole, page, :text, page_ctx(page, whole))

            cond do
              # the model failed outright (no text) and nothing can take over:
              # report it so the page is retried, not saved as empty
              failed?(attempt) and rest == [] ->
                throw({:page_model_failed, spec.name, attempt[:error]})

              attempt.ok or rest == [] ->
                regions =
                  Enum.map(
                    regions,
                    &Map.merge(&1, %{
                      text: nil,
                      model: spec.name,
                      tier: 1,
                      flags: [],
                      attempts: []
                    })
                  )

                {attempt.text,
                 [
                   Map.merge(whole, %{
                     order: -1,
                     label: "page",
                     score: 1.0,
                     text: nil,
                     model: spec.name,
                     tier: 1,
                     flags: attempt.flags,
                     attempts: [Map.drop(attempt, [:text])]
                   })
                   | regions
                 ]}

              true ->
                {nil, recognize_regions(regions, page, rest, opts)}
            end

          _ ->
            {nil, recognize_regions(regions, page, tiers, opts)}
        end

      text =
        page_text ||
          ocr_regions
          |> Enum.map(& &1.text)
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join("\n\n")

      # every region's every model call failed (server down or erroring):
      # an error to retry, not an empty page
      attempts = Enum.flat_map(ocr_regions, &(&1[:attempts] || []))

      if page_text == nil and attempts != [] and Enum.all?(attempts, &failed?/1) do
        a = List.last(attempts)
        throw({:page_model_failed, a.model, a[:error]})
      end

      {:ok,
       %{
         text: text,
         regions: ocr_regions,
         layout_model: layout.model,
         layout_ms: layout.elapsed_ms,
         elapsed_ms: System.monotonic_time(:millisecond) - t0,
         tiers_used:
           ocr_regions |> Enum.map(& &1.tier) |> Enum.reject(&is_nil/1) |> Enum.frequencies(),
         flagged: Enum.count(ocr_regions, &(&1.flags != [])),
         confidence: page_confidence(ocr_regions)
       }}
    end
  end

  defp recognize_regions(regions, page, tiers, opts) do
    regions
    |> Task.async_stream(
      fn r ->
        if Layout.text_label?(r.label),
          do: recognize_region(r, page, tiers),
          else: Map.merge(r, %{text: nil, model: nil, tier: nil, flags: [], attempts: []})
      end,
      # some model servers can't batch differently sized images (mlx-vlm +
      # Nemotron Parse returns 500s), so a model spec may cap concurrency
      max_concurrency: min(Keyword.get(opts, :concurrency, 4), hd(tiers)[:concurrency] || 4),
      timeout: :infinity,
      ordered: true
    )
    |> Enum.map(fn {:ok, r} -> r end)
  end

  defp page_ctx(page, region) do
    %{expected_scripts: page[:expected_scripts], region_area: region.area, label: region.label}
  end

  defp layout(img, page, opts) do
    if Keyword.get(opts, :layout, true) do
      case Layout.detect(img, direction: page[:direction] || "ltr") do
        {:ok, %{regions: [_ | _]} = l} ->
          {:ok, l}

        {:ok, l} ->
          {:ok, whole_page(l.width, l.height, l.model)}

        {:error, e} ->
          Logger.warning("layout failed (#{inspect(e)}), using whole page")
          {:ok, whole_page_from_page(page)}
      end
    else
      {:ok, whole_page_from_page(page)}
    end
  end

  defp whole_page_from_page(page) do
    {w, h} = upright_size(page)
    s = @working_size / max(w, h)
    whole_page(round(w * s), round(h * s), "none")
  end

  # the working-size image layout runs on, turned upright (`page.rotation`,
  # clockwise degrees, set by `process_route/3`)
  defp fetch_working(page),
    do:
      IIIFImage.fetch(
        page.image_service,
        GlamScribe.IIIF.fit(@working_size, page.width, page.height),
        page[:rotation] || 0
      )

  defp upright_size(%{rotation: r} = page) when r in [90, 270], do: {page.height, page.width}
  defp upright_size(page), do: {page.width, page.height}

  # a layout box (upright working-size pixels) in the page's own full-size pixels
  defp to_page(bbox, layout, page) do
    {w, _} = upright_size(page)
    scale = w / layout.width

    bbox
    |> Enum.map(&(&1 * scale))
    |> GlamScribe.Regions.unrotate(page[:rotation] || 0, page.width, page.height)
    |> clamp(page)
  end

  defp whole_page(w, h, model) do
    %{
      width: w,
      height: h,
      model: model,
      elapsed_ms: 0,
      regions: [%{bbox: [0, 0, w, h], label: "text", score: 1.0, order: 0}]
    }
  end

  @doc """
  Process a page with a route decided elsewhere (e.g. by a volunteer's
  browser; string or atom keys): applies its rotation and runs its pipeline.
  """
  def process_route(page, route, opts \\ []) do
    get = fn k -> Map.get(route, k, Map.get(route, to_string(k))) end
    pipeline = get.(:pipeline)
    rotate = if get.(:rotate) in [90, 180, 270], do: get.(:rotate), else: 0

    # rotate (clockwise) by what the page is off from upright
    fix = rem(360 - rotate, 360)

    # layout runs on the upright page; its regions come back in the page's
    # own pixels (the IIIF canvas), and crops are turned upright as fetched
    page = if fix == 0, do: page, else: Map.put(page, :rotation, fix)

    with {:ok, r} <- process(page, pipeline, opts) do
      {:ok, Map.put(r, :route, route)}
    end
  end

  defp clamp([x1, y1, x2, y2], page) do
    [max(x1, 0), max(y1, 0), min(x2, page.width), min(y2, page.height)]
  end

  defp recognize_region(region, page, tiers) do
    task = Layout.task_for(region.label)

    ctx = %{
      expected_scripts: page[:expected_scripts],
      region_area: region.area,
      label: region.label
    }

    {final, attempts} =
      Enum.reduce_while(Enum.with_index(tiers, 1), {nil, []}, fn {spec, tier},
                                                                 {_best, attempts} ->
        attempt = run_tier(spec, tier, region, page, task, ctx)
        attempts = attempts ++ [attempt]

        if attempt.ok or tier == length(tiers),
          do: {:halt, {pick_best(attempts), attempts}},
          else: {:cont, {attempt, attempts}}
      end)

    Map.merge(region, %{
      text: final.text,
      model: final.model,
      tier: final.tier,
      flags: final.flags,
      attempts: Enum.map(attempts, &Map.drop(&1, [:text]))
    })
  end

  defp run_tier(spec, tier, region, page, task, ctx) do
    spec = resolve_model(spec, page)

    with {:ok, crop} <-
           IIIFImage.fetch_region(
             page.image_service,
             region.bbox,
             spec[:crop_max] || @crop_max,
             page[:rotation] || 0
           ),
         {:ok, res} <- Recognizer.recognize(spec, crop, prompt: Models.prompt(spec, task)) do
      text =
        postprocess(spec[:postprocess], res.text)

      q =
        Quality.assess(
          %{res | text: text},
          Map.put(ctx, :confidence_threshold, spec[:confidence_threshold])
        )

      text = if :repetition in q.flags, do: trim_repetition(text), else: text

      %{
        model: spec.name,
        tier: tier,
        text: text,
        ok: q.ok,
        flags: q.flags,
        ms: res.elapsed_ms,
        tokens: res.tokens,
        confidence: res[:confidence]
      }
    else
      {:error, e} ->
        Logger.warning("tier #{tier} #{spec.name} failed: #{inspect(e) |> String.slice(0, 300)}")

        %{
          model: spec.name,
          tier: tier,
          text: "",
          ok: false,
          flags: [:error],
          ms: 0,
          tokens: 0,
          error: e |> inspect() |> String.slice(0, 300)
        }
    end
  end

  defp failed?(attempt), do: :error in attempt.flags and attempt[:text] in [nil, ""]

  # Prefer the first clean attempt; otherwise the last attempt that produced text.
  defp pick_best(attempts) do
    Enum.find(attempts, & &1.ok) ||
      attempts |> Enum.reverse() |> Enum.find(&(&1.text != "")) ||
      List.last(attempts)
  end

  # Script-specific engines (e.g. RapidOCR) pick a model id from the page's
  # expected scripts via `model_for: %{latin: "rapidocr:es", ...}`.
  defp resolve_model(%{model_for: map} = spec, page) do
    key =
      case page[:expected_scripts] do
        [:han, :kana | _] -> :japanese
        [s | _] -> s
        _ -> :default
      end

    %{spec | model: Map.get(map, key) || Map.fetch!(map, :default)}
  end

  defp resolve_model(spec, _page), do: spec

  @doc "Token-weighted page confidence from the attempts that were kept."
  def page_confidence(regions) do
    confs =
      for r <- regions,
          r[:attempts] not in [nil, []],
          a = Enum.find(r.attempts, &(&1.tier == r.tier)),
          c = a && a[:confidence],
          c != nil,
          do: c

    n = confs |> Enum.map(& &1.n) |> Enum.sum()

    if n == 0 do
      nil
    else
      %{
        mean_logprob: Float.round(Enum.sum(Enum.map(confs, &(&1.mean_logprob * &1.n))) / n, 4),
        low_rate: Float.round(Enum.sum(Enum.map(confs, &(&1.low_rate * &1.n))) / n, 4),
        n: n
      }
    end
  end

  defp postprocess(:html, t), do: GlamScribe.HtmlText.to_text(t)
  defp postprocess(:dots_layout, t), do: GlamScribe.DotsLayout.to_text(t)

  defp postprocess(:lighton, t),
    do: t |> GlamScribe.HtmlText.to_text() |> GlamScribe.HtmlText.strip_figure_descriptions()

  defp postprocess(:nemotron, t), do: nemotron_text(t)

  # Any model may emit HTML tables (GLM-OCR does for table regions).
  defp postprocess(_, t) do
    t = clean(t)
    if Regex.match?(~r/<t(able|r|d)\b/iu, t), do: GlamScribe.HtmlText.to_text(t), else: t
  end

  # a picture block keeps its text only when there is this much of it
  @picture_min_letters 40

  @doc """
  Text from Nemotron Parse's tagged output
  (`<x_..><y_..>text<x_..><y_..><class_..>` blocks): coordinates and class
  tags removed, Markdown escapes undone, HTML tables to text.

  `<class_Picture>` blocks usually hold text inside a graphic (a logo, a
  stamp, a figure label) that transcriptions leave out, so they're dropped,
  unless they hold at least #{@picture_min_letters} letters: a quantized
  build (the browser's q4) once classed a whole poster's text as a picture.
  """
  def nemotron_text(t) do
    t
    |> String.split(~r/\n\s*\n/u)
    |> Enum.map(fn block ->
      {String.contains?(block, "<class_Picture>"),
       String.replace(block, ~r/<(x|y)_[0-9.]+>|<class_[A-Za-z_-]+>/u, "")}
    end)
    |> Enum.reject(fn {picture?, text} -> picture? and letters(text) < @picture_min_letters end)
    |> Enum.map_join("\n\n", &elem(&1, 1))
    |> String.replace(~r/\\([*_#\[\]()`~>|-])/u, "\\1")
    |> GlamScribe.HtmlText.to_text()
  end

  defp letters(text), do: length(Regex.scan(~r/\p{L}/u, text))

  # Nemotron Parse classes → the layout labels the page viewer colours
  @nemotron_labels %{
    "Page-header" => "header",
    "Page-footer" => "footer",
    "Section-header" => "paragraph_title",
    "Title" => "doc_title",
    "Text" => "text",
    "List-item" => "text",
    "Picture" => "picture",
    "Table" => "table",
    "Caption" => "caption",
    "Footnote" => "footnote",
    "Formula" => "formula"
  }

  @doc """
  Nemotron Parse's own blocks as page regions: each
  `<x_..><y_..>text<x_..><y_..><class_..>` block gives a box (corners
  normalised to the page, scaled here to `width` × `height` pixels), its
  class as a layout label, its reading order and its text. Blocks without
  both corners are skipped.

      iex> [r] = GlamScribe.PageProcessor.nemotron_regions("<x_0.1><y_0.2>Hi<x_0.5><y_0.3><class_Title>", 1000, 2000)
      iex> {r["label"], r["bbox"], r["text"]}
      {"doc_title", [100.0, 400.0, 500.0, 600.0], "Hi"}
  """
  def nemotron_regions(raw, width, height) when is_binary(raw) do
    ~r/<x_([0-9.]+)><y_([0-9.]+)>(.*?)<x_([0-9.]+)><y_([0-9.]+)><class_([A-Za-z_-]+)>/su
    |> Regex.scan(raw, capture: :all_but_first)
    |> Enum.with_index()
    |> Enum.map(fn {[x0, y0, text, x1, y1, class], i} ->
      [x0, y0, x1, y1] = Enum.map([x0, y0, x1, y1], &parse_float/1)

      %{
        "label" => Map.get(@nemotron_labels, class, String.downcase(class)),
        "bbox" => [x0 * width, y0 * height, x1 * width, y1 * height],
        "order" => i,
        "model" => "nemotron",
        "text" => text |> String.replace(~r/\\([*_#\[\]()`~>|-])/u, "\\1") |> String.trim()
      }
    end)
  end

  def nemotron_regions(_raw, _width, _height), do: []

  defp parse_float(s) do
    {f, _} = Float.parse(if String.starts_with?(s, "."), do: "0" <> s, else: s)
    f
  end

  @doc "Strip wrappers models like to add."
  def clean(text) do
    text
    |> String.replace(~r/\A\s*```[a-z]*\s*\n?/u, "")
    |> String.replace(~r/\n?```\s*\z/u, "")
    |> String.trim()
  end

  @doc "Cut a runaway repetition down to its first occurrence."
  def trim_repetition(text) do
    String.replace(text, ~r/(.{1,60}?)\1{7,}/us, "\\1")
  end
end
