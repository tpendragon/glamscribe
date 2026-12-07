defmodule GlamScribe.PageRouter do
  @moduledoc """
  Per-page model routing.

  1. `raw_page/1` — the routing models' raw outputs (the tiny ONNX page
     classifier: material, layout, has_text, orientation, a weak script
     guess; the crop script model; PP-DocLayoutV3), run by the volunteer
     (a browser, or the command-line worker) and decoded by
     `GlamScribe.RawClassification`.
  2. Script is taken from the catalog language when known (strong, cheap);
     the classifier's script guess is only a fallback.
  3. `decide/4` — the eval-driven routing table (`GlamScribe.RoutingPolicy`)
     for the `:accurate` or `:volunteer` profile.
  """

  alias GlamScribe.{IIIFImage, Layout}

  @dense_note ", in tiles (too dense for one reading)"

  # read options as routes carry them (atom keys)
  @read_keys %{
    "mode" => :mode,
    "max_side" => :max_side,
    "page_max_side" => :page_max_side,
    "max_pixels" => :max_pixels,
    "max_new_tokens" => :max_new_tokens,
    "dry" => :dry,
    # another prompt than the model's own, on a whole-page read (LightOnOCR-3's
    # "grounding": boxes per block, GlamScribe.ModelBlocks)
    "prompt" => :prompt
  }

  @doc """
  Run the routing models on a page and return their raw outputs
  (`GlamScribe.RawClassification`'s input), as the command-line worker sends
  them: the page classifier on the 512 px image, then on the 1600 px image
  the crop script model (when `router/model/script_crops.onnx` is installed)
  and PP-DocLayoutV3.
  """
  def raw_page(page) do
    with {:ok, img} <- IIIFImage.fetch(page.image_service, side(512, page)),
         {:ok, heads} <- GlamScribe.RouterModel.raw(img) do
      {:ok,
       page |> refine_raw() |> Map.merge(%{"v" => 1, "page" => Map.delete(heads, "elapsed_ms")})}
    end
  end

  # the script model's windows and the layout regions on the 1600 px image,
  # as a volunteer would send them (each optional)
  defp refine_raw(page) do
    script? = GlamScribe.ScriptModel.available?()
    layout? = Layout.available?()

    with true <- script? or layout?,
         {:ok, img} <- IIIFImage.fetch(page.image_service, side(1600, page)) do
      %{}
      |> put_ok(
        "script",
        script? && GlamScribe.ScriptModel.raw(img),
        &Map.delete(&1, "elapsed_ms")
      )
      |> put_ok(
        "layout",
        layout? && Layout.detect(img),
        &GlamScribe.RawClassification.layout_map/1
      )
    else
      _ -> %{}
    end
  end

  defp put_ok(m, key, {:ok, x}, f), do: Map.put(m, key, f.(x))
  defp put_ok(m, _key, _, _f), do: m

  # no bigger than the page itself (some servers refuse to upscale)
  defp side(max, page), do: GlamScribe.IIIF.fit(max, page[:width], page[:height])

  @doc """
  Add PP-DocLayoutV3's table/TOC call (`GlamScribe.TableKind`) to a
  classification as `"table_kind"` (`"table"`, `"toc"` or nil). `decide/4`
  treats a table or TOC found this way as `table_or_toc` layout even when the
  page classifier missed it (it called both Spanish table pages "simple").
  """
  def merge_layout(c, layout),
    do: Map.put(c, "table_kind", GlamScribe.TableKind.from_layout(layout))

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
  The decision step: classifier output (string keys, as
  `GlamScribe.RawClassification.classify/1` or a volunteer's browser returns
  it) + catalog script hints -> route. No model
  runs here, so a coordinator can apply it to a classification a volunteer
  submitted. The route names one pipeline; whoever reads the page runs
  exactly that (in their runtime: MLX or GGUF), never a stand-in.

  `catalog` is what the item's record says: its language as a string, or
  `%{language: …, metadata: …}`; Greek pages then also get an
  `orthography` (`GlamScribe.GreekOrthography`), since browser models read
  monotonic Greek but not polytonic.
  """
  def decide(c, expected_scripts, profile, catalog \\ nil)
      when profile in [:accurate, :volunteer] do
    scripts = resolve_scripts(expected_scripts, c["scripts"])
    {language, metadata} = catalog(catalog)

    table_kind = if c["table_kind"] in ["table", "toc"], do: c["table_kind"]
    {material, material_p, override} = material(c, scripts, metadata)

    attrs = %{
      scripts: scripts,
      language: language,
      material: material,
      material_p: material_p,
      # a table or TOC found by PP-DocLayoutV3 counts even if the page classifier missed it
      layout: if(table_kind, do: "table_or_toc", else: c["layout"]),
      table_kind: table_kind,
      has_text: c["has_text"],
      rotate: rotation(c, scripts),
      orthography: if(:greek in scripts, do: GlamScribe.GreekOrthography.of(metadata, language))
    }

    # canonical pipeline name; whoever runs it maps it to their runtime
    # (`GlamScribe.Models.for_runtime/1`), since a coordinator's config says
    # nothing about a volunteer's machine
    {pipeline, reason, read} = pick(attrs, profile)
    # orthography only means something on Greek pages
    route =
      attrs
      |> Map.merge(%{pipeline: pipeline, reason: reason})
      |> Map.merge(override)
      |> then(&if(&1.orthography, do: &1, else: Map.delete(&1, :orthography)))

    # how a browser reads a page routed to a browser pipeline (atom keys, as
    # the route has always carried them)
    case read do
      nil ->
        route

      read ->
        Map.put(route, :read, for({k, v} <- read, key = @read_keys[k], into: %{}, do: {key, v}))
    end
  end

  @doc """
  A stored route (`decide/4`'s, as JSON: string keys) decided again under a
  new `catalog` (as for `decide/4`), from the page attributes it recorded:
  for when an item's language becomes known after its pages were sorted
  (`GlamScribe.ItemLanguage`). Who routed it and the rest stay.
  """
  def redecide(%{} = route, profile, catalog) when profile in [:accurate, :volunteer] do
    {language, metadata} = catalog(catalog)
    scripts = GlamScribe.Scripts.parse(List.wrap(route["scripts"]))
    orthography = if :greek in scripts, do: GlamScribe.GreekOrthography.of(metadata, language)

    attrs = %{
      scripts: scripts,
      language: language,
      material: route["material"],
      material_p: route["material_p"],
      layout: route["layout"],
      table_kind: route["table_kind"],
      has_text: route["has_text"],
      rotate: route["rotate"],
      orthography: orthography
    }

    {pipeline, reason, read} = pick(attrs, profile)

    route
    |> Map.merge(%{"language" => language, "pipeline" => pipeline, "reason" => reason})
    |> put_or_drop("orthography", orthography)
    |> put_or_drop("read", read && Map.take(read, Map.keys(@read_keys)))
    # (a page found too dense for one reading stays so)
    |> then(&if(route["dense"], do: dense(&1), else: &1))
  end

  @doc """
  A route for a page too dense to read in one go (a volunteer's reading ran
  out of tokens): marked `"dense"`, read in tiles of about the route's
  `max_side` cut from the page at near its own size (`browser_worker/tiles.js`),
  each with the route's token budget. Whole-page settings (the page size, a
  pixel cap, another prompt, whose boxes would be the tile's) don't apply.

      iex> GlamScribe.PageRouter.dense(%{"pipeline" => "browser-lighton3-1b", "reason" => "Table",
      ...>   "read" => %{"mode" => "page", "max_side" => 1540, "max_new_tokens" => 8192, "prompt" => "grounding"}})
      %{"pipeline" => "browser-lighton3-1b", "reason" => "Table, in tiles (too dense for one reading)", "dense" => true,
        "read" => %{"mode" => "tiles", "max_side" => 1540, "max_new_tokens" => 8192}}
  """
  def dense(%{} = route) do
    read =
      (route["read"] || %{})
      |> Map.drop(~w(page_max_side max_pixels prompt))
      |> Map.put("mode", "tiles")
      |> Map.put_new("max_side", 1540)

    reason = String.replace_suffix(route["reason"] || "", @dense_note, "") <> @dense_note
    Map.merge(route, %{"dense" => true, "read" => read, "reason" => reason})
  end

  @doc """
  The route to read a page a volunteer's sorter called blank (a `none`
  route, as JSON), so a reading settles it instead of a second sorter: the
  route its kind of page would get if it had text (`has_text` true; an
  image-only layout read as a simple page), marked `"check" => "blank"`.
  An empty reading then finishes it as blank.

  A blank page shows no material ("none") and often no script, which would
  make it "Unclassified"; `book` gives the kind of page the rest of its book
  is (`%{"material" => ..., "scripts" => [...]}`, from
  `GlamScribe.Volunteer.book_kind/1`), used where the page says nothing.
  """
  def blank_check(%{} = none_route, catalog, book \\ %{}) do
    layout = if none_route["layout"] == "image_only", do: "simple", else: none_route["layout"]

    from_book =
      for {key, unknown} <- [{"material", [nil, "none"]}, {"scripts", [nil, []]}],
          none_route[key] in unknown and book[key] not in unknown,
          into: %{},
          do: {key, book[key]}

    none_route
    |> Map.merge(from_book)
    |> Map.merge(%{"has_text" => true, "layout" => layout})
    |> redecide(:volunteer, catalog)
    |> Map.put("check", "blank")
  end

  defp put_or_drop(map, key, nil), do: Map.delete(map, key)
  defp put_or_drop(map, key, value), do: Map.put(map, key, value)

  # The page classifier calls photographed printed books "manuscript" when
  # the page stack and binding show at the edge (the versos of a 1928
  # Earhart book, page after page: its manuscript training pages are mostly
  # photos of bound codices). When the catalog says the item is a printed
  # book, the best print class wins instead (`material_override:
  # "catalog"`, the model's call kept as `material_model`). Not on Arabic,
  # Hebrew or Syriac pages: lithographed books in those scripts are
  # handwriting, which the manuscript route reads better. Needs the model's
  # probabilities (`material_probs`); without them its call stands.
  @print_materials ~w(printed typewritten woodblock)
  @lithograph_scripts [:arabic, :hebrew, :syriac]

  defp material(
         %{"material" => "manuscript_premodern", "material_probs" => %{} = probs} = c,
         scripts,
         md
       ) do
    best =
      probs
      |> Map.take(@print_materials)
      |> Enum.filter(fn {_, p} -> is_number(p) end)
      |> Enum.max_by(&elem(&1, 1), fn -> nil end)

    if best && printed_book?(md) && not Enum.any?(scripts, &(&1 in @lithograph_scripts)) do
      {m, p} = best
      {m, p, %{material_override: "catalog", material_model: "manuscript_premodern"}}
    else
      {c["material"], c["material_p"], %{}}
    end
  end

  defp material(c, _scripts, _md), do: {c["material"], c["material_p"], %{}}

  @format_keys ["Format", "Content Type", "Type", "Resource Type"]

  @doc """
  Whether the catalog record (IIIF metadata, label → value or values) says
  the item is a printed book: a format or type field naming a book, and not
  a manuscript.

      iex> GlamScribe.PageRouter.printed_book?(%{"Format" => ["Book"]})
      true
      iex> GlamScribe.PageRouter.printed_book?(%{"Content Type" => "Books"})
      true
      iex> GlamScribe.PageRouter.printed_book?(%{"Format" => ["Manuscript book"]})
      false
      iex> GlamScribe.PageRouter.printed_book?(%{"Format" => "Notebook"})
      false
      iex> GlamScribe.PageRouter.printed_book?(nil)
      false
  """
  def printed_book?(%{} = md) do
    values = for k <- @format_keys, v <- List.wrap(md[k]), is_binary(v), do: v

    Enum.any?(values, &(&1 =~ ~r/\bbooks?\b/i)) and
      not Enum.any?(values, &(&1 =~ ~r/manuscript/i))
  end

  def printed_book?(_), do: false

  # `GlamScribe.RoutingPolicy`: proposals from the evals, approved on
  # `/evals/routing`. Volunteers get a browser model where the evals show one
  # within ~0.01 cer_w of the accurate pick.
  defp pick(attrs, profile) do
    case no_text(attrs) do
      nil -> GlamScribe.RoutingPolicy.choose(attrs, profile)
      reason -> {"none", reason, nil}
    end
  end

  # The page classifier's orientation isn't trusted on Hebrew (upright Hebrew
  # reads as 180; checked against hinted scripts too). The crop script model's
  # is (held-out upright pages: 389/390 kept upright), so its rotation stands.
  defp rotation(%{"rotate_source" => "script_model"} = c, _scripts),
    do: normalize_rotate(c["rotate"])

  defp rotation(c, scripts),
    do: if(:hebrew in scripts, do: 0, else: normalize_rotate(c["rotate"]))

  defp normalize_rotate(r) when r in [0, 90, 180, 270], do: r
  defp normalize_rotate(_), do: 0

  defp catalog(%{} = c), do: {c[:language], c[:metadata]}
  defp catalog(language), do: {language, nil}

  @doc "Catalog-language scripts win; otherwise the classifier's guess."
  def resolve_scripts(hint, _classifier) when is_list(hint) and hint != [], do: hint

  def resolve_scripts(_, classifier) do
    classifier
    |> List.wrap()
    |> Enum.reject(&(&1 == "none"))
    |> GlamScribe.Scripts.parse()
  end

  defp no_text(%{has_text: false}), do: "no text detected"
  defp no_text(%{layout: "image_only"}), do: "image only"
  defp no_text(_), do: nil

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
  A route's reason in plain words for the interface. Some reasons are the
  classifier's labels ("manuscript_premodern", "table/TOC"), as the retired
  hand-made table gave them; stored routes keep whatever they were given.

      iex> GlamScribe.PageRouter.describe_reason("manuscript_premodern")
      "Manuscript"
      iex> GlamScribe.PageRouter.describe_reason("Chinese table of contents")
      "Chinese table of contents"
  """
  def describe_reason(nil), do: "Unspecified"
  def describe_reason(r) when is_binary(r), do: Map.get(@reason_words, r, r)
end
