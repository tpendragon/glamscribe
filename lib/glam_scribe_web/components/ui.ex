defmodule GlamScribeWeb.UI do
  @moduledoc """
  Small Tailwind components and formatting helpers shared by the GlamScribe
  LiveViews (status pills, progress bars, metric cells, region overlays).
  """
  use Phoenix.Component

  # ---- pipelines -----------------------------------------------------------------

  @doc """
  A pipeline's short name, linked to its entry on `/models`, with the full
  description (model, maker, size, how it reads) on hover.
  """
  attr :id, :string, required: true, doc: "pipeline id, e.g. \"nemotron-page\""
  attr :class, :any, default: nil
  attr :label, :string, default: nil, doc: "override the short name"

  def pipeline(assigns) do
    assigns = assign(assigns, :info, GlamScribe.PipelineInfo.get(assigns.id))

    ~H"""
    <a
      href={"/models#" <> GlamScribe.PipelineInfo.anchor(@id)}
      title={GlamScribe.PipelineInfo.tooltip(@id)}
      data-pipeline={@id}
      class={[
        "underline decoration-dotted decoration-stone-300 underline-offset-2 hover:decoration-stone-500",
        @class
      ]}
    >{@label || @info.short}</a>
    """
  end

  # ---- formatting --------------------------------------------------------------

  @doc "Formats a 0..1 error rate as a percentage (rates can exceed 1)."
  def pct(nil), do: "—"
  def pct(v) when is_number(v), do: :erlang.float_to_binary(v * 100.0, decimals: 1) <> "%"

  def num(v, d) when is_number(v), do: :erlang.float_to_binary(v * 1.0, decimals: d)
  def num(_, _), do: "—"

  def secs(ms) when is_number(ms), do: num(ms / 1000, 1) <> "s"
  def secs(_), do: "—"

  def date(nil), do: "—"
  def date(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")

  @doc "A count with thousands separators: `12345` → `\"12,345\"` (`nil` → `\"0\"`)."
  def delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  def delimit(_), do: "0"

  @doc """
  A delimited count with its noun, pluralised: `plural(1, "item")` →
  `"1 item"`, `plural(12345, "page")` → `"12,345 pages"`.
  """
  def plural(n, singular, plural \\ nil)
  def plural(1, singular, _), do: "1 " <> singular
  def plural(n, singular, plural), do: delimit(n) <> " " <> (plural || singular <> "s")

  @doc """
  A page's or item's status in readers' and volunteers' words (the stored
  values — queued, processing, done, error(s) — stay on admin screens).
  """
  def status_word("queued"), do: "Waiting"
  def status_word("processing"), do: "Being read"
  def status_word("done"), do: "Finished"
  def status_word(s) when s in ~w(error errors), do: "Couldn't read"
  def status_word(s), do: s

  @doc """
  Background/text style for an error-rate cell: green at 0, amber around 15%,
  red at >= 40%.
  """
  def cer_style(nil), do: "background-color: transparent"

  def cer_style(cer) do
    t = min(max(cer / 0.4, 0.0), 1.0)
    hue = round(145 - 120 * t)

    "background-color: oklch(93% #{num(0.05 + 0.06 * t, 3)} #{hue}); color: oklch(32% 0.09 #{hue})"
  end

  @doc "Language/direction attributes for an eval category like `ar_print`."
  def lang_for(nil), do: nil

  def lang_for(category) do
    case category |> String.split("_") |> hd() do
      l when l in ~w(en ru ja ar) -> l
      _ -> nil
    end
  end

  # ---- region labels -----------------------------------------------------------

  @label_groups %{
    title: ~w(title doc_title paragraph_title heading figure_title),
    table: ~w(table),
    formula: ~w(formula display_formula),
    furniture: ~w(header footer page_number number footnote),
    caption: ~w(caption),
    image: ~w(image figure seal chart picture decoration)
  }

  @group_colors %{
    text: "#257de0",
    title: "#6a4ce2",
    table: "#d28e05",
    formula: "#e24d8b",
    furniture: "#78716c",
    caption: "#f47230",
    image: "#008a17"
  }

  def label_group(label) do
    Enum.find_value(@label_groups, :text, fn {g, ls} -> if label in ls, do: g end)
  end

  def label_color(label), do: Map.fetch!(@group_colors, label_group(label))

  @doc """
  A layout label in readers' words ("Heading", "Page number", …), or `nil`
  for ordinary text, which needs no label.
  """
  def block_label("page_number"), do: "Page number"
  def block_label("number"), do: "Page number"
  def block_label("footnote"), do: "Footnote"
  def block_label("header"), do: "Running head"
  def block_label("footer"), do: "Footer"

  def block_label(label) do
    case label_group(label) do
      :title -> "Heading"
      :table -> "Table"
      :formula -> "Formula"
      :caption -> "Caption"
      :image -> "Picture"
      _ -> nil
    end
  end

  # ---- components --------------------------------------------------------------

  attr :status, :string, required: true
  attr :admin, :boolean, default: false, doc: "show the stored value instead of the plain word"

  def status_pill(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[11px] font-medium ring-1 ring-inset",
      status_class(@status)
    ]}>
      <span class={[
        "size-1.5 rounded-full bg-current",
        @status in ~w(processing queued running) && "animate-pulse"
      ]} />
      {if @admin, do: @status, else: status_word(@status)}
    </span>
    """
  end

  defp status_class("done"), do: "bg-emerald-50 text-emerald-700 ring-emerald-200"
  defp status_class("processing"), do: "bg-sky-50 text-sky-700 ring-sky-200"
  defp status_class("running"), do: "bg-sky-50 text-sky-700 ring-sky-200"
  defp status_class("queued"), do: "bg-amber-50 text-amber-700 ring-amber-200"
  defp status_class(s) when s in ~w(error errors), do: "bg-red-50 text-red-700 ring-red-200"
  defp status_class(_), do: "bg-stone-100 text-stone-600 ring-stone-200"

  attr :done, :integer, default: 0
  attr :total, :integer, default: 0

  def progress(assigns) do
    assigns =
      assign(assigns, :w, if(assigns.total > 0, do: assigns.done / assigns.total * 100, else: 0))

    ~H"""
    <div class="flex items-center gap-2">
      <div class="h-1.5 w-28 overflow-hidden rounded-full bg-stone-200">
        <div
          class="h-full rounded-full bg-emerald-500 transition-[width] duration-500"
          style={"width: #{@w}%"}
        />
      </div>
      <span class="text-xs tabular-nums text-stone-500">{delimit(@done)} of {delimit(@total)}</span>
    </div>
    """
  end

  attr :label, :string, required: true

  def label_chip(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1 font-mono text-[10px] uppercase tracking-wide text-stone-500">
      <span class="size-2 rounded-sm" style={"background-color: #{label_color(@label)}"} />
      {@label}
    </span>
    """
  end

  attr :class, :string, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def chip(assigns) do
    ~H"""
    <span
      class={[
        "inline-flex items-center rounded bg-stone-100 px-1.5 py-0.5 font-mono text-[10px] text-stone-600",
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  attr :cer, :float, default: nil
  attr :class, :string, default: nil

  def cer_cell(assigns) do
    ~H"""
    <span
      class={["inline-block rounded px-1.5 py-0.5 font-mono text-xs tabular-nums", @class]}
      style={cer_style(@cer)}
    >
      {pct(@cer)}
    </span>
    """
  end

  @doc """
  A IIIF page image with an SVG overlay of region boxes. Boxes are in
  full-resolution pixel space; the SVG's viewBox maps them to whatever size
  the image is displayed at.
  """
  attr :id, :string, required: true
  attr :image_service, :string, required: true
  attr :width, :integer, required: true
  attr :height, :integer, required: true
  attr :regions, :list, default: []
  attr :size, :integer, default: 1600
  attr :alt, :string, default: "Picture of the page"

  attr :highlights, :list,
    default: [],
    doc: "search matches to mark: `%{x, y, w, h, selected}` in the same pixel space"

  def page_image(assigns) do
    assigns =
      assign(assigns,
        w: assigns.width || 1000,
        h: assigns.height || 1400,
        fs: max(assigns.width || 1000, assigns.height || 1400) / 55,
        px: GlamScribe.IIIF.fit(assigns.size, assigns.width, assigns.height)
      )

    ~H"""
    <div id={@id} class="relative bg-stone-200 shadow-sm ring-1 ring-stone-300">
      <img
        src={"#{@image_service}/full/!#{@px},#{@px}/0/default.jpg"}
        alt={@alt}
        class="block h-auto w-full"
        style={"aspect-ratio: #{@w} / #{@h}"}
      />
      <svg
        :if={@regions != []}
        viewBox={"0 0 #{@w} #{@h}"}
        preserveAspectRatio="none"
        class="absolute inset-0 h-full w-full"
      >
        <g :for={{r, i} <- Enum.with_index(@regions)} data-region={i} class="cursor-pointer">
          <% [x1, y1, x2, y2] = bbox(r) %>
          <rect
            class="region-box"
            data-region={i}
            x={x1}
            y={y1}
            width={max(x2 - x1, 1)}
            height={max(y2 - y1, 1)}
            fill={label_color(r["label"])}
            fill-opacity="0.06"
            stroke={if(flags(r) != [], do: "#dc2626", else: label_color(r["label"]))}
            stroke-width="1.5"
            stroke-dasharray={if(flags(r) != [], do: "6 3")}
            vector-effect="non-scaling-stroke"
          >
            <title>{"##{i + 1} #{r["label"]}"}</title>
          </rect>
          <rect
            x={x1}
            y={y1}
            width={@fs * 1.6}
            height={@fs * 1.25}
            fill={label_color(r["label"])}
          />
          <text
            x={x1 + @fs * 0.8}
            y={y1 + @fs * 0.95}
            font-size={@fs}
            text-anchor="middle"
            fill="white"
            font-family="ui-monospace, monospace"
            font-weight="600"
          >
            {i + 1}
          </text>
        </g>
      </svg>
      <svg
        :if={@highlights != []}
        viewBox={"0 0 #{@w} #{@h}"}
        preserveAspectRatio="none"
        class="pointer-events-none absolute inset-0 h-full w-full"
        aria-hidden="true"
      >
        <rect
          :for={b <- @highlights}
          class={["search-hit", b.selected && "animate-pulse"]}
          data-selected={b.selected}
          x={b.x}
          y={b.y}
          width={max(b.w, 1)}
          height={max(b.h, 1)}
          fill="#f59e0b"
          fill-opacity={if(b.selected, do: "0.28", else: "0.14")}
          stroke="#d97706"
          stroke-width={if(b.selected, do: "3", else: "1.5")}
          vector-effect="non-scaling-stroke"
        />
      </svg>
    </div>
    """
  end

  def bbox(%{"bbox" => [x1, y1, x2, y2]}), do: [x1, y1, x2, y2]
  def bbox(_), do: [0, 0, 0, 0]

  def flags(%{"flags" => fs}), do: fs |> List.wrap() |> Enum.filter(&is_binary/1)
  def flags(_), do: []

  @doc "Regions sorted by reading order (regions without order keep their position)."
  def in_reading_order(regions) do
    regions
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.with_index()
    |> Enum.sort_by(fn {r, i} -> {if(is_number(r["order"]), do: r["order"], else: i), i} end)
    |> Enum.map(&elem(&1, 0))
  end
end
