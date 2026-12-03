defmodule GlamScribeWeb.EvalCategoryLive do
  @moduledoc """
  All eval pages in one category, with every pipeline's CER per page.
  Volunteer gold pages (`GlamScribe.Evals.gold?/1`) are listed for admins
  only; the public sees how many are hidden, and the means include them.
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.Evals
  alias GlamScribeWeb.UserAuth

  @impl true
  def mount(%{"category" => category}, _session, socket) do
    {pages, rows} = Evals.category_matrix(category)
    gold = Evals.gold_ids()
    admin? = UserAuth.admin?(socket)

    {hidden, shown} =
      if admin?, do: {[], pages}, else: Enum.split_with(pages, &MapSet.member?(gold, &1.id))

    {:ok,
     socket
     |> assign(:page_title, category)
     |> assign(:category, category)
     |> assign(:pages, shown)
     |> assign(:hidden_pages, length(hidden))
     # admins see which pages are gold
     |> assign(:gold, if(admin?, do: gold, else: MapSet.new()))
     |> assign(:rows, rows)
     |> assign(:categories, Evals.categories())}
  end

  defp cer_class(c) when c <= 0.05, do: "bg-emerald-100 text-emerald-900"
  defp cer_class(c) when c <= 0.15, do: "bg-lime-100 text-lime-900"
  defp cer_class(c) when c <= 0.3, do: "bg-amber-100 text-amber-900"
  defp cer_class(_), do: "bg-red-100 text-red-900"

  defp fmt(c), do: :erlang.float_to_binary(c / 1, decimals: 3)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:evals}>
      <div class="flex flex-col gap-6">
        <div class="flex flex-wrap items-baseline justify-between gap-2">
          <h1 class="text-lg font-semibold tracking-tight">{String.replace(@category, "_", " ")}</h1>
          <.link navigate={~p"/evals"} class="text-sm text-stone-600 hover:underline">← dashboard</.link>
        </div>

        <nav id="category-nav" class="flex flex-wrap gap-1 text-xs">
          <.link
            :for={{c, n} <- @categories}
            navigate={~p"/evals/categories/#{c}"}
            class={[
              "rounded-full border px-2 py-0.5",
              if(c == @category,
                do: "border-stone-800 bg-stone-800 text-white",
                else: "border-stone-200 bg-white text-stone-700 hover:border-stone-400"
              )
            ]}
          >
            {String.replace(c, "_", " ")} <span class="opacity-60">{n}</span>
          </.link>
        </nav>

        <p
          :if={@hidden_pages > 0}
          id="category-hidden"
          class="flex items-center gap-2 rounded-lg bg-stone-100 px-3 py-2 text-sm text-stone-600"
        >
          <.icon name="hero-eye-slash" class="size-4 text-stone-400" />
          {@hidden_pages} {if @hidden_pages == 1, do: "page is", else: "pages are"} hidden: used to check volunteers (the means include them).
        </p>

        <section
          id="category-pages"
          class="grid grid-cols-[minmax(0,1fr)] gap-4 sm:grid-cols-2 lg:grid-cols-3"
        >
          <.link
            :for={p <- @pages}
            id={"category-page-#{p.id}"}
            navigate={~p"/evals/pages/#{p.id}"}
            class="rounded-lg border border-stone-200 bg-white p-2 hover:border-stone-400"
          >
            <img
              src={"#{p.image_service}/full/!480,480/0/default.jpg"}
              alt={p.id}
              loading="lazy"
              class="mx-auto max-h-64 w-auto rounded-sm"
            />
            <div class="mt-2 text-xs">
              <div class="font-mono text-stone-700">
                {p.id}
                <span
                  :if={MapSet.member?(@gold, p.id)}
                  id={"gold-#{p.id}"}
                  class="ml-1 rounded-full bg-amber-100 px-1.5 font-sans text-[10px] text-amber-800"
                >
                  gold
                </span>
              </div>
              <div class="text-stone-500">
                canvas {p.canvas_label} · {String.length(p.ground_truth || "")} GT chars
              </div>
            </div>
          </.link>
        </section>

        <section class="relative overflow-x-auto rounded-lg border border-stone-200 bg-white">
          <table class="w-full text-sm">
            <thead class="border-b border-stone-200 bg-stone-50 text-[11px] uppercase tracking-wide text-stone-500">
              <tr>
                <th class="px-3 py-2 text-left font-medium">Pipeline (latest run)</th>
                <th class="px-3 py-2 text-center font-medium">Mean CER</th>
                <th :for={p <- @pages} class="px-3 py-2 text-center font-mono font-medium normal-case">
                  {p.id |> String.split("__") |> List.last()}
                </th>
              </tr>
            </thead>
            <tbody>
              <tr :for={r <- @rows} id={"category-row-#{r.run_id}"} class="border-t border-stone-100">
                <td class="px-3 py-1.5">
                  <.link navigate={~p"/evals/runs/#{r.run_id}"} class="hover:underline">{r.label}</.link>
                  <span class="text-xs text-stone-400">#{r.run_id}</span>
                </td>
                <td
                  id={"category-mean-#{r.run_id}"}
                  class={["px-3 py-1.5 text-center tabular-nums", cer_class(r.mean)]}
                >
                  {fmt(r.mean)}
                </td>
                <td
                  :for={p <- @pages}
                  id={"category-cell-#{r.run_id}-#{p.id}"}
                  class="px-1 py-1 text-center"
                >
                  <%= case r.by_page[p.id] do %>
                    <% {cer, run_id} -> %>
                      <.link
                        navigate={~p"/evals/pages/#{p.id}?run=#{run_id}"}
                        class={[
                          "block rounded px-2 py-0.5 tabular-nums hover:ring-1 hover:ring-stone-400",
                          cer_class(cer)
                        ]}
                      >
                        {fmt(cer)}
                      </.link>
                    <% nil -> %>
                      <span class="text-stone-300">–</span>
                  <% end %>
                </td>
              </tr>
            </tbody>
          </table>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
