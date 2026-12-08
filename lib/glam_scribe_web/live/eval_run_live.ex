defmodule GlamScribeWeb.EvalRunLive do
  use GlamScribeWeb, :live_view

  alias GlamScribe.Evals
  alias GlamScribeWeb.UserAuth

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    run = Evals.get_run!(id)

    # volunteer gold pages: per-page rows for admins; the public gets a count
    # and their mean (the run's totals include them)
    gold = if UserAuth.admin?(socket), do: MapSet.new(), else: Evals.gold_ids()
    {hidden, shown} = Enum.split_with(run.results, &MapSet.member?(gold, &1.page_key))

    {:ok,
     socket
     |> assign(:page_title, "Run ##{run.id} · #{run.pipeline}")
     |> assign(:run, run)
     |> assign(:by_category, (run.summary["by_category"] || %{}) |> Enum.sort())
     |> assign(:hidden, hidden_summary(hidden))
     |> stream(:results, shown)}
  end

  defp hidden_summary([]), do: nil

  defp hidden_summary(results) do
    cers = for %{cer: c} <- results, is_number(c), do: c
    %{pages: length(results), cer: if(cers != [], do: Enum.sum(cers) / length(cers))}
  end

  defp layout_label(run),
    do: if(Map.get(run.config || %{}, "layout", true) == false, do: "whole page", else: "layout")

  defp tiers(run), do: run.config |> Map.get("tiers", []) |> List.wrap()

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:evals}>
      <:crumbs>
        <.link navigate={~p"/evals"} class="hover:text-stone-800">Evals</.link>
        <.icon name="hero-chevron-right-mini" class="size-4 text-stone-300" />
        <span class="font-medium text-stone-800">Run #{@run.id}</span>
      </:crumbs>

      <div class="flex flex-col gap-6">
        <header class="flex flex-wrap items-end justify-between gap-4">
          <div>
            <h1 class="flex items-center gap-2 text-xl font-semibold tracking-tight">
              {@run.pipeline}
              <span class="text-sm font-normal text-stone-500">({layout_label(@run)})</span>
              <.status_pill status={@run.status} admin />
            </h1>
            <p :if={@run.notes} class="mt-1 text-sm text-stone-600">{@run.notes}</p>
            <div class="mt-2 flex flex-wrap items-center gap-1.5 text-xs text-stone-500">
              <span>{date(@run.inserted_at)}</span>
              <span class="text-stone-300">·</span>
              <.chip :for={t <- tiers(@run)} title={t["backend"]}>{t["name"]} → {t["model"]}</.chip>
            </div>
          </div>
          <dl class="grid grid-cols-4 gap-px overflow-hidden rounded-lg border border-stone-200 bg-stone-200 text-center shadow-sm">
            <div
              :for={
                {label, val} <- [
                  {"CER", pct(@run.summary["overall"]["cer"])},
                  {"WER", pct(@run.summary["overall"]["wer"])},
                  {"BoW F1", num(@run.summary["overall"]["bow_f1"], 3)},
                  {"s / page", num(@run.summary["overall"]["sec_per_page"], 1)}
                ]
              }
              class="bg-white px-4 py-2"
            >
              <dt class="text-[10px] uppercase tracking-wide text-stone-500">{label}</dt>
              <dd class="font-mono text-lg tabular-nums">{val}</dd>
            </div>
          </dl>
        </header>

        <section :if={@by_category != []} class="flex flex-wrap gap-2">
          <div
            :for={{cat, m} <- @by_category}
            class="rounded-md border border-stone-200 bg-white px-3 py-2 shadow-xs"
          >
            <div class="text-[11px] font-medium text-stone-600">{String.replace(cat, "_", " ")}</div>
            <div class="mt-1 flex items-center gap-2">
              <.cer_cell cer={m["cer"]} />
              <span class="font-mono text-[10px] text-stone-400">
                wer {pct(m["wer"])} · {num(m["sec_per_page"], 1)}s/p · n={m["pages"]}
              </span>
            </div>
          </div>
        </section>

        <p
          :if={@hidden}
          id="results-hidden"
          class="flex items-center gap-2 rounded-lg bg-stone-100 px-3 py-2 text-sm text-stone-600"
        >
          <.icon name="hero-eye-slash" class="size-4 text-stone-400" />
          {@hidden.pages} {if @hidden.pages == 1, do: "page is", else: "pages are"} hidden: used to check volunteers · mean CER {pct(
            @hidden.cer
          )}
        </p>

        <div class="relative overflow-x-auto rounded-lg border border-stone-200 bg-white shadow-sm">
          <table class="w-full text-sm">
            <thead class="border-b border-stone-200 bg-stone-50 text-left text-[11px] uppercase tracking-wide text-stone-500">
              <tr>
                <th class="px-3 py-2 font-medium">Page</th>
                <th class="px-3 py-2 font-medium">Category</th>
                <th class="px-3 py-2 text-right font-medium">CER</th>
                <th class="px-3 py-2 text-right font-medium">WER</th>
                <th class="px-3 py-2 text-right font-medium">BoW F1</th>
                <th class="px-3 py-2 text-right font-medium">Time</th>
                <th class="px-3 py-2 text-right font-medium">Chars (hyp/ref)</th>
                <th class="px-3 py-2 text-right font-medium">Regions</th>
                <th class="px-3 py-2 font-medium">Notes</th>
              </tr>
            </thead>
            <tbody id="results" phx-update="stream" class="divide-y divide-stone-100">
              <tr id="results-empty" class="hidden only:table-row">
                <td colspan="9" class="px-3 py-8 text-center text-stone-400">No results.</td>
              </tr>
              <tr
                :for={{dom_id, r} <- @streams.results}
                id={dom_id}
                class="cursor-pointer transition-colors hover:bg-amber-50/50"
                phx-click={JS.navigate(~p"/evals/pages/#{r.page_key}?run=#{@run.id}")}
              >
                <td class="px-3 py-1.5">
                  <.link
                    navigate={~p"/evals/pages/#{r.page_key}?run=#{@run.id}"}
                    class="font-mono text-xs hover:underline"
                  >
                    {r.page_key}
                  </.link>
                </td>
                <td class="px-3 py-1.5 text-xs text-stone-600">{r.category}</td>
                <td class="px-3 py-1.5 text-right"><.cer_cell cer={r.cer} /></td>
                <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums">{pct(r.wer)}</td>
                <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums">
                  {num(r.bow_f1, 3)}
                </td>
                <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums">
                  {secs(r.elapsed_ms)}
                </td>
                <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums text-stone-500">
                  {r.stats["hyp_chars"]}/{r.stats["ref_chars"]}
                </td>
                <td class="px-3 py-1.5 text-right font-mono text-xs tabular-nums">
                  {length(r.regions || [])}
                </td>
                <td class="px-3 py-1.5 text-xs">
                  <span :if={r.stats["error"]} class="text-red-700" title={r.stats["error"]}>error</span>
                  <span :if={(r.stats["flagged"] || 0) > 0} class="text-red-700">
                    {r.stats["flagged"]} flagged
                  </span>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
