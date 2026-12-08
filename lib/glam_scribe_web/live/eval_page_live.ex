defmodule GlamScribeWeb.EvalPageLive do
  use GlamScribeWeb, :live_view

  alias GlamScribe.{Evals, TextDiff}
  alias GlamScribeWeb.UserAuth

  @impl true
  def mount(%{"key" => key}, _session, socket) do
    case Enum.find(Evals.pages(), &(&1.id == key)) do
      nil ->
        {:ok,
         socket |> put_flash(:error, "No eval page #{key}.") |> push_navigate(to: ~p"/evals")}

      page ->
        # a volunteer gold page: its answers (transcription, outputs,
        # diffs, per-page scores) are for admins only
        gold? = Evals.gold?(page)
        hidden? = gold? and not UserAuth.admin?(socket)

        {:ok,
         socket
         |> assign(:page_title, key)
         |> assign(:page, if(hidden?, do: %{id: page.id, category: page.category}, else: page))
         |> assign(:gold, gold?)
         |> assign(:hidden, hidden?)
         |> assign(:lang, lang_for(page.category))
         |> assign(:results, if(hidden?, do: [], else: Evals.results_for_page(key)))
         |> assign(:show_boxes, true)}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    results = socket.assigns.results
    run_id = params["run"] && Integer.parse(params["run"])

    selected =
      case run_id do
        {id, _} -> Enum.find(results, &(&1.eval_run_id == id))
        _ -> nil
      end || List.first(results)

    # a run loaded from a record without outputs has only its scores
    diff =
      if selected && selected.output,
        do:
          socket.assigns.page.ground_truth
          |> then(&GlamScribe.Metrics.closest_reading(selected.output, &1))
          |> TextDiff.diff_tokens(selected.output),
        else: []

    {:noreply,
     socket
     |> assign(:selected, selected)
     |> assign(:diff, diff)
     |> assign(:diff_stats, diff |> Enum.map(fn {op, t} -> {op, t} end) |> TextDiff.stats())}
  end

  @impl true
  def handle_event("toggle_boxes", _, socket), do: {:noreply, update(socket, :show_boxes, &(!&1))}

  defp run_label(run) do
    mode =
      if Map.get(run.config || %{}, "layout", true) == false, do: "whole page", else: "layout"

    "#{run.pipeline} (#{mode})"
  end

  defp op_class(:eq), do: "text-stone-800"

  defp op_class(:del),
    do: "rounded-sm bg-red-100 px-0.5 text-red-800 line-through decoration-red-500/70"

  defp op_class(:ins), do: "rounded-sm bg-emerald-100 px-0.5 text-emerald-900"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:evals} full_bleed>
      <:crumbs>
        <.link navigate={~p"/evals"} class="hover:text-stone-800">Evals</.link>
        <%= if @selected do %>
          <.icon name="hero-chevron-right-mini" class="size-4 text-stone-300" />
          <.link navigate={~p"/evals/runs/#{@selected.eval_run_id}"} class="hover:text-stone-800">
            Run #{@selected.eval_run_id}
          </.link>
        <% end %>
        <.icon name="hero-chevron-right-mini" class="size-4 text-stone-300" />
        <span class="font-mono text-xs font-medium text-stone-800">{@page.id}</span>
      </:crumbs>

      <section :if={@hidden} id="gold-hidden" class="mx-auto max-w-xl px-4 py-16 text-center">
        <.icon name="hero-eye-slash" class="size-8 text-stone-400" />
        <h1 class="mt-3 text-lg font-semibold text-stone-800">Hidden: used to check volunteers</h1>
        <p class="mt-2 text-sm text-stone-600">
          This page is one of the hidden test pages whose known transcription checks
          volunteers' readings, so its transcription, model outputs and per-page scores
          aren't shown. Its scores still count in each run's and category's totals.
        </p>
        <.link
          navigate={~p"/evals/categories/#{@page.category}"}
          class="mt-4 inline-block text-sm text-stone-600 underline hover:text-stone-900"
        >
          {String.replace(@page.category, "_", " ")} results
        </.link>
      </section>

      <div
        :if={!@hidden}
        class="grid min-h-[calc(100vh-2.75rem)] grid-cols-1 lg:grid-cols-[minmax(0,5fr)_minmax(0,7fr)]"
      >
        <%!-- image --%>
        <section class="border-r border-stone-200 bg-stone-200/60 p-4">
          <div class="sticky top-15">
            <div class="mb-2 flex items-center justify-between text-xs text-stone-600">
              <span>
                <.chip>{@page.category}</.chip>
                <span class="ml-1">{@page.canvas_label}</span>
                <span
                  :if={@gold}
                  id="gold-badge"
                  class="ml-1 rounded-full bg-amber-100 px-2 py-0.5 text-[11px] font-medium text-amber-800"
                >
                  volunteer gold · hidden from the public
                </span>
              </span>
              <button
                :if={@selected && (@selected.regions || []) != []}
                id="toggle-boxes"
                phx-click="toggle_boxes"
                class="inline-flex items-center gap-1 rounded px-1.5 py-0.5 hover:bg-white"
              >
                <.icon
                  name={if(@show_boxes, do: "hero-eye", else: "hero-eye-slash")}
                  class="size-3.5"
                /> regions
              </button>
            </div>
            <div
              class="mx-auto"
              style={"max-width: calc((100vh - 8rem) * #{@page.width / max(@page.height, 1)})"}
            >
              <.page_image
                id="eval-page-image"
                image_service={@page.image_service}
                width={@page.width}
                height={@page.height}
                size={1400}
                regions={
                  if(@show_boxes && @selected,
                    do: in_reading_order(@selected.regions || []),
                    else: []
                  )
                }
              />
            </div>
          </div>
        </section>

        <section class="flex min-w-0 flex-col gap-4 p-4">
          <%!-- run switcher --%>
          <div class="relative overflow-x-auto rounded-lg border border-stone-200 bg-white shadow-sm">
            <table id="page-runs" class="w-full text-xs">
              <thead class="bg-stone-50 text-left text-[10px] uppercase tracking-wide text-stone-500">
                <tr>
                  <th class="px-3 py-1.5 font-medium">Run</th>
                  <th class="px-3 py-1.5 font-medium">Pipeline</th>
                  <th class="px-3 py-1.5 text-right font-medium">CER</th>
                  <th class="px-3 py-1.5 text-right font-medium">WER</th>
                  <th class="px-3 py-1.5 text-right font-medium">BoW F1</th>
                  <th class="px-3 py-1.5 text-right font-medium">Time</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-stone-100">
                <tr :if={@results == []}>
                  <td colspan="6" class="px-3 py-6 text-center text-stone-400">
                    No runs have scored this page yet.
                  </td>
                </tr>
                <tr
                  :for={r <- @results}
                  id={"page-run-#{r.eval_run_id}"}
                  phx-click={JS.patch(~p"/evals/pages/#{@page.id}?run=#{r.eval_run_id}")}
                  class={[
                    "cursor-pointer transition-colors",
                    if(@selected && @selected.id == r.id,
                      do: "bg-amber-50 shadow-[inset_3px_0_0_var(--color-amber-500)]",
                      else: "hover:bg-stone-50"
                    )
                  ]}
                >
                  <td class="px-3 py-1.5 font-mono text-stone-400">#{r.eval_run_id}</td>
                  <td class="px-3 py-1.5 font-medium">
                    <.link patch={~p"/evals/pages/#{@page.id}?run=#{r.eval_run_id}"}>
                      {run_label(r.eval_run)}
                    </.link>
                  </td>
                  <td class="px-3 py-1.5 text-right"><.cer_cell cer={r.cer} /></td>
                  <td class="px-3 py-1.5 text-right font-mono tabular-nums">{pct(r.wer)}</td>
                  <td class="px-3 py-1.5 text-right font-mono tabular-nums">{num(r.bow_f1, 3)}</td>
                  <td class="px-3 py-1.5 text-right font-mono tabular-nums">{secs(r.elapsed_ms)}</td>
                </tr>
              </tbody>
            </table>
          </div>

          <%!-- diff --%>
          <div
            :if={@selected && @selected.output}
            class="rounded-lg border border-stone-200 bg-white shadow-sm"
          >
            <div class="flex flex-wrap items-center gap-3 border-b border-stone-200 px-3 py-2 text-xs">
              <span class="font-semibold text-stone-700">Word diff</span>
              <span class="text-stone-400">ground truth → {run_label(@selected.eval_run)}</span>
              <span class="ml-auto flex items-center gap-3 font-mono text-[11px]">
                <span class="text-stone-500">{@diff_stats.eq} same</span>
                <span class="rounded-sm bg-red-100 px-1 text-red-800 line-through">{@diff_stats.del} missing</span>
                <span class="rounded-sm bg-emerald-100 px-1 text-emerald-900">{@diff_stats.ins} extra</span>
              </span>
            </div>
            <div
              id="word-diff"
              lang={@lang}
              dir="auto"
              class="ocr-text max-h-[60vh] overflow-y-auto p-4 text-[15px] leading-7"
            >
              <%= for {op, toks} <- @diff, tok <- toks do %>
                <span class={op_class(op)}>{tok.text}</span>{" "}<span
                  :if={tok.break and op != :del}
                  class="block h-3"
                ></span>
              <% end %>
            </div>
          </div>

          <%!-- side by side --%>
          <div class="grid grid-cols-1 gap-4 xl:grid-cols-2">
            <div class="rounded-lg border border-stone-200 bg-white shadow-sm">
              <div class="border-b border-stone-200 px-3 py-2 text-xs font-semibold text-stone-700">
                Ground truth
                <span
                  :if={@page.ground_truth && String.contains?(@page.ground_truth, "⟦")}
                  id="optional-note"
                  class="ml-2 font-normal text-stone-500"
                >
                  ⟦…⟧ optional (e.g. struck through): scored and diffed with or without it
                </span>
              </div>
              <div
                id="ground-truth"
                lang={@lang}
                dir="auto"
                class="ocr-text max-h-[70vh] overflow-y-auto whitespace-pre-wrap break-words p-4 text-[15px]"
                phx-no-format
              >{@page.ground_truth || "(no ground truth)"}</div>
            </div>
            <div :if={@selected} class="rounded-lg border border-stone-200 bg-white shadow-sm">
              <div class="flex items-center gap-2 border-b border-stone-200 px-3 py-2 text-xs">
                <span class="font-semibold text-stone-700">Output</span>
                <span class="text-stone-400">{run_label(@selected.eval_run)} · run #{@selected.eval_run_id}</span>
              </div>
              <div
                :if={@selected.output}
                id="run-output"
                lang={@lang}
                dir="auto"
                class="ocr-text max-h-[70vh] overflow-y-auto whitespace-pre-wrap break-words p-4 text-[15px]"
                phx-no-format
              >{@selected.output}</div>
              <p :if={!@selected.output} id="output-missing" class="p-4 text-sm text-stone-500">
                This run's text wasn't kept, only its scores.
              </p>
            </div>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
