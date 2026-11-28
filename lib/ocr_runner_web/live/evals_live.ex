defmodule OcrRunnerWeb.EvalsLive do
  use OcrRunnerWeb, :live_view

  alias OcrRunner.Evals

  # categorical slots, fixed order (validated palette, light mode)
  @series ~w(#257de0 #f47230 #00b894 #f2a600 #ee7fac #008a17 #6a4ce2 #ec4647)

  @impl true
  def mount(_params, _session, socket) do
    runs = Evals.list_runs()
    rows = matrix_rows(runs)
    categories = rows |> Enum.flat_map(&Map.keys(&1.by_category)) |> Enum.uniq() |> Enum.sort()

    {:ok,
     socket
     |> assign(:page_title, "Evals")
     |> assign(:run_count, length(runs))
     |> assign(:rows, rows)
     |> assign(:categories, categories)
     |> assign(:routes, Evals.routes())
     |> assign(:page_groups, Evals.pages() |> Enum.group_by(& &1.category) |> Enum.sort())
     |> stream(:runs, runs)}
  end

  @doc false
  # Latest finished run per {pipeline, layout?}.
  def matrix_rows(runs) do
    runs
    |> Enum.filter(&(&1.status == "done" and is_map(&1.summary["by_category"])))
    |> Enum.group_by(&{&1.pipeline, layout?(&1)})
    |> Enum.map(fn {{pipeline, layout}, rs} ->
      run = Enum.max_by(rs, & &1.id)

      %{
        key: "#{pipeline}-#{layout}",
        label: "#{pipeline} (#{if layout, do: "layout", else: "whole page"})",
        run: run,
        overall: run.summary["overall"] || %{},
        by_category: run.summary["by_category"] || %{}
      }
    end)
    |> Enum.sort_by(&{&1.overall["cer_w"] || &1.overall["cer"] || 99, &1.label})
    |> Enum.with_index()
    |> Enum.map(fn {row, i} ->
      Map.put(row, :color, Enum.at(@series, rem(i, length(@series))))
    end)
  end

  defp layout?(run), do: Map.get(run.config || %{}, "layout", true) != false

  defp short_cat(c), do: String.replace(c, "_", " ")

  # short names for the route rows; browser models say so
  @route_labels %{
    "browser-lighton3-1b" => "LightOn 3 1B · browser",
    "browser-lighton3-4b" => "LightOn 3 4B · browser",
    "browser-chandra2" => "Chandra 2 · browser",
    "chandra-page" => "Chandra 2",
    "lighton4b" => "LightOn 3 4B",
    "ovis" => "OvisOCR3",
    "genizah-v21b" => "Genizah",
    "tesseract" => "Tesseract",
    "nemotron-page" => "Nemotron",
    "qwen35-4b>chandra" => "Qwen 4B → Chandra",
    "none" => "no OCR"
  }
  defp route_label(p), do: Map.get(@route_labels, p, p)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} section={:evals}>
      <div class="flex flex-col gap-8">
        <section>
          <div class="mb-2 flex items-baseline justify-between">
            <h1 class="text-lg font-semibold tracking-tight">
              Pipeline × category
              <.link
                navigate={~p"/evals/queue"}
                class="ml-3 text-sm font-normal text-stone-600 hover:underline"
              >
                queue &amp; progress →
              </.link>
              <.link
                navigate={~p"/evals/routing"}
                id="routing-review-link"
                class="ml-3 text-sm font-normal text-stone-600 hover:underline"
              >
                routing review →
              </.link>
            </h1>
            <span class="text-xs text-stone-500">
              CER (lower is better) of the latest run per pipeline & layout mode · sec/page beneath ·
              the top rows show where the router sends each kind of page today
            </span>
          </div>
          <%= if @rows == [] do %>
            <div class="rounded-lg border border-dashed border-stone-300 p-10 text-center text-sm text-stone-400">
              No finished eval runs yet.
            </div>
          <% else %>
            <div class="overflow-x-auto rounded-lg border border-stone-200 bg-white shadow-sm">
              <table id="eval-matrix" class="w-full text-sm">
                <thead class="border-b border-stone-200 bg-stone-50 text-[11px] uppercase tracking-wide text-stone-500">
                  <tr>
                    <th class="px-3 py-2 text-left font-medium">Pipeline</th>
                    <th class="px-3 py-2 text-center font-medium">Overall</th>
                    <th :for={c <- @categories} class="px-3 py-2 text-center font-medium">
                      <.link
                        navigate={~p"/evals/categories/#{c}"}
                        class="hover:text-stone-900 hover:underline"
                      >
                        {short_cat(c)}
                      </.link>
                    </th>
                  </tr>
                </thead>
                <tbody id="matrix-routes" class="border-b-2 border-stone-200 bg-amber-50/30">
                  <tr
                    :for={
                      {profile, title, note} <- [
                        {:volunteer, "Routed: volunteers", "browser where it's as good"},
                        {:accurate, "Routed: accurate", "best model, any runtime"}
                      ]
                    }
                    id={"route-#{profile}"}
                  >
                    <td class="whitespace-nowrap px-3 py-2">
                      <div class="text-xs font-semibold text-stone-700">{title}</div>
                      <div class="text-[11px] text-stone-400">{note}</div>
                    </td>
                    <td class="border-r border-stone-100 px-3 py-2"></td>
                    <td :for={c <- @categories} class="px-2 py-2 text-center align-top">
                      <div class="flex flex-col items-center gap-0.5">
                        <span
                          :for={{pipeline, n} <- get_in(@routes, [c, profile]) || []}
                          id={"route-#{profile}-#{c}-#{pipeline}"}
                          title={"#{n} eval page(s) routed to #{pipeline}"}
                          class={[
                            "whitespace-nowrap rounded px-1.5 py-0.5 text-[10px] font-medium",
                            if(String.starts_with?(pipeline, "browser-"),
                              do: "bg-amber-100 text-amber-900",
                              else: "bg-stone-100 text-stone-600"
                            )
                          ]}
                        >
                          {route_label(pipeline)}{if length(get_in(@routes, [c, profile])) > 1,
                            do: " ×#{n}"}
                        </span>
                      </div>
                    </td>
                  </tr>
                </tbody>
                <tbody class="divide-y divide-stone-100">
                  <tr :for={row <- @rows} id={"matrix-#{row.key}"} class="hover:bg-stone-50/60">
                    <td class="whitespace-nowrap px-3 py-2">
                      <.link
                        navigate={~p"/evals/runs/#{row.run.id}"}
                        class="flex items-center gap-2 font-medium hover:underline"
                      >
                        <span class="size-2.5 rounded-sm" style={"background-color: #{row.color}"} />
                        {row.label}
                      </.link>
                      <div class="pl-4.5 text-[11px] text-stone-400">run #{row.run.id}</div>
                    </td>
                    <td class="border-r border-stone-100 px-3 py-2 text-center">
                      <.metric_cell m={row.overall} />
                    </td>
                    <td :for={c <- @categories} class="px-3 py-2 text-center">
                      <.metric_cell m={row.by_category[c]} />
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>

            <.cer_chart rows={@rows} categories={@categories} />
          <% end %>
        </section>

        <section>
          <div class="mb-2 flex items-baseline justify-between">
            <h2 class="text-lg font-semibold tracking-tight">Runs</h2>
            <span class="text-xs text-stone-500">{@run_count} runs</span>
          </div>
          <div class="overflow-x-auto rounded-lg border border-stone-200 bg-white shadow-sm">
            <table class="w-full text-sm">
              <thead class="border-b border-stone-200 bg-stone-50 text-left text-[11px] uppercase tracking-wide text-stone-500">
                <tr>
                  <th class="px-3 py-2 font-medium">#</th>
                  <th class="px-3 py-2 font-medium">Pipeline</th>
                  <th class="px-3 py-2 font-medium">Mode</th>
                  <th class="px-3 py-2 font-medium">Notes</th>
                  <th class="px-3 py-2 font-medium">Date</th>
                  <th class="px-3 py-2 text-right font-medium">Pages</th>
                  <th class="px-3 py-2 text-right font-medium">CER</th>
                  <th class="px-3 py-2 text-right font-medium">WER</th>
                  <th class="px-3 py-2 text-right font-medium">BoW F1</th>
                  <th class="px-3 py-2 text-right font-medium">s/page</th>
                </tr>
              </thead>
              <tbody id="runs" phx-update="stream" class="divide-y divide-stone-100">
                <tr id="runs-empty" class="hidden only:table-row">
                  <td colspan="10" class="px-3 py-8 text-center text-stone-400">No runs yet.</td>
                </tr>
                <tr
                  :for={{dom_id, run} <- @streams.runs}
                  id={dom_id}
                  class="cursor-pointer transition-colors hover:bg-amber-50/50"
                  phx-click={JS.navigate(~p"/evals/runs/#{run.id}")}
                >
                  <td class="px-3 py-1.5 font-mono text-xs text-stone-400">{run.id}</td>
                  <td class="px-3 py-1.5">
                    <.link navigate={~p"/evals/runs/#{run.id}"} class="font-medium hover:underline">
                      {run.pipeline}
                    </.link>
                  </td>
                  <td class="px-3 py-1.5 text-xs text-stone-500">
                    {if layout?(run), do: "layout", else: "whole page"}
                  </td>
                  <td class="max-w-xs truncate px-3 py-1.5 text-xs text-stone-600" title={run.notes}>
                    {run.notes}
                  </td>
                  <td class="whitespace-nowrap px-3 py-1.5 text-xs tabular-nums text-stone-500">
                    {date(run.inserted_at)}
                    <.status_pill :if={run.status != "done"} status={run.status} />
                  </td>
                  <td class="px-3 py-1.5 text-right text-xs tabular-nums">
                    {run.summary["overall"]["pages"]}
                  </td>
                  <td class="px-3 py-1.5 text-right">
                    <.cer_cell cer={run.summary["overall"]["cer"]} />
                  </td>
                  <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums">
                    {pct(run.summary["overall"]["wer"])}
                  </td>
                  <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums">
                    {num(run.summary["overall"]["bow_f1"], 3)}
                  </td>
                  <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums">
                    {num(run.summary["overall"]["sec_per_page"], 1)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section>
          <h2 class="mb-2 text-sm font-semibold">Eval pages by category</h2>
          <div class="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
            <.link
              :for={{cat, pages} <- @page_groups}
              navigate={~p"/evals/categories/#{cat}"}
              class="group rounded-lg border border-stone-200 bg-white p-2 hover:border-stone-400"
            >
              <div class="mb-1 flex items-baseline justify-between text-xs">
                <span class="font-medium text-stone-800">{short_cat(cat)}</span>
                <span class="text-stone-500">{length(pages)} pages</span>
              </div>
              <div class="flex gap-1">
                <img
                  :for={p <- Enum.take(pages, 4)}
                  src={"#{p.image_service}/full/!120,120/0/default.jpg"}
                  alt={p.id}
                  loading="lazy"
                  class="h-16 w-auto rounded-sm border border-stone-100 object-cover"
                />
              </div>
            </.link>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr :m, :map, default: nil

  defp metric_cell(assigns) do
    ~H"""
    <%= if @m && @m["cer"] do %>
      <div
        class="flex flex-col items-center gap-0.5"
        title={"WER #{pct(@m["wer"])} · BoW F1 #{num(@m["bow_f1"], 3)} · #{@m["pages"]} pages"}
      >
        <.cer_cell cer={@m["cer"]} class="min-w-14" />
        <span class="font-mono text-[10px] tabular-nums text-stone-400">{num(@m["sec_per_page"], 1)} s/p</span>
      </div>
    <% else %>
      <span class="text-stone-300">—</span>
    <% end %>
    """
  end

  attr :rows, :list, required: true
  attr :categories, :list, required: true

  # Grouped horizontal bars: one group per category, one bar per pipeline row.
  defp cer_chart(assigns) do
    n = length(assigns.rows)
    bar_h = 9
    gap = 2
    group_h = n * (bar_h + gap) + 14

    max_cer =
      assigns.rows |> Enum.flat_map(fn r -> Enum.map(Map.values(r.by_category), & &1["cer"]) end)

    max_cer = max_cer |> Enum.reject(&is_nil/1) |> Enum.max(fn -> 0.1 end)
    # clip at 100% so one runaway run doesn't flatten the rest
    scale_max = min(max(max_cer, 0.1), 1.0)
    ticks = for t <- [0, 0.25, 0.5, 0.75, 1.0], t <= scale_max + 1.0e-9, do: t

    assigns =
      assign(assigns,
        bar_h: bar_h,
        gap: gap,
        group_h: group_h,
        label_w: 120,
        plot_w: 560,
        scale_max: scale_max,
        ticks: ticks,
        height: length(assigns.categories) * group_h + 24
      )

    ~H"""
    <figure class="mt-4 rounded-lg border border-stone-200 bg-white p-4 shadow-sm">
      <figcaption class="mb-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-stone-600">
        <span class="font-semibold text-stone-700">CER by category</span>
        <span :for={row <- @rows} class="flex items-center gap-1.5">
          <span class="size-2.5 rounded-sm" style={"background-color: #{row.color}"} />{row.label}
        </span>
      </figcaption>
      <svg
        id="cer-chart"
        viewBox={"0 0 #{@label_w + @plot_w + 50} #{@height}"}
        class="w-full max-w-3xl"
        role="img"
        aria-label="CER by category per pipeline"
      >
        <g :for={t <- @ticks}>
          <line
            x1={@label_w + t / @scale_max * @plot_w}
            x2={@label_w + t / @scale_max * @plot_w}
            y1="0"
            y2={@height - 18}
            stroke="#e7e5e4"
            stroke-width="1"
          />
          <text
            x={@label_w + t / @scale_max * @plot_w}
            y={@height - 4}
            font-size="10"
            text-anchor="middle"
            fill="#78716c"
          >
            {round(t * 100)}%
          </text>
        </g>
        <g
          :for={{c, ci} <- Enum.with_index(@categories)}
          transform={"translate(0 #{ci * @group_h + 4})"}
        >
          <text
            x={@label_w - 8}
            y={(@group_h - 14) / 2 + 4}
            font-size="11"
            text-anchor="end"
            fill="#44403c"
          >
            {short_cat(c)}
          </text>
          <g :for={{row, ri} <- Enum.with_index(@rows)}>
            <% m = row.by_category[c] %>
            <% cer = m && m["cer"] %>
            <rect
              :if={cer}
              x={@label_w}
              y={ri * (@bar_h + @gap)}
              width={max(min(cer / @scale_max, 1.0) * @plot_w, 1)}
              height={@bar_h}
              rx="2"
              fill={row.color}
            >
              <title>
                {"#{row.label} · #{short_cat(c)}: CER #{pct(cer)}, #{num(m["sec_per_page"], 1)} s/page"}
              </title>
            </rect>
            <text
              :if={cer && cer > @scale_max}
              x={@label_w + @plot_w + 4}
              y={ri * (@bar_h + @gap) + @bar_h - 1}
              font-size="9"
              fill="#44403c"
            >
              {pct(cer)} ›
            </text>
          </g>
        </g>
      </svg>
    </figure>
    """
  end
end
