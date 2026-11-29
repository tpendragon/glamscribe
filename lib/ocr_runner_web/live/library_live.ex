defmodule OcrRunnerWeb.LibraryLive do
  use OcrRunnerWeb, :live_view

  alias OcrRunner.Library

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Library.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Library")
     |> load_items()}
  end

  defp load_items(socket) do
    rows =
      Library.list_items()
      |> Enum.map(fn {item, done, total} ->
        %{id: item.id, item: item, done: done || 0, total: total || 0}
      end)

    socket
    |> assign(:item_count, length(rows))
    |> stream(:items, rows, reset: true)
  end

  @impl true
  def handle_info({:item_updated, _id}, socket), do: {:noreply, load_items(socket)}
  def handle_info({:page_updated, _item_id, _page_id}, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:library}>
      <div class="flex flex-col gap-6">
        <section>
          <div class="mb-2 flex items-baseline justify-between">
            <h1 class="text-lg font-semibold tracking-tight">Library</h1>
            <span class="text-xs text-stone-500">{@item_count} items</span>
          </div>
          <div class="overflow-hidden rounded-lg border border-stone-200 bg-white shadow-sm">
            <table class="w-full text-sm">
              <thead class="border-b border-stone-200 bg-stone-50 text-left text-[11px] uppercase tracking-wide text-stone-500">
                <tr>
                  <th class="px-3 py-2 font-medium">Item</th>
                  <th class="px-3 py-2 font-medium">Pipeline</th>
                  <th class="px-3 py-2 font-medium">Status</th>
                  <th class="px-3 py-2 font-medium">Pages</th>
                  <th class="px-3 py-2 font-medium">Updated</th>
                </tr>
              </thead>
              <tbody id="items" phx-update="stream" class="divide-y divide-stone-100">
                <tr id="items-empty" class="hidden only:table-row">
                  <td colspan="5" class="px-3 py-10 text-center text-stone-400">
                    No items yet.
                  </td>
                </tr>
                <tr
                  :for={{dom_id, row} <- @streams.items}
                  id={dom_id}
                  class="group cursor-pointer transition-colors hover:bg-amber-50/50"
                  phx-click={JS.navigate(~p"/items/#{row.id}")}
                >
                  <td class="max-w-md px-3 py-2">
                    <.link
                      navigate={~p"/items/#{row.id}"}
                      class="block truncate font-medium text-stone-900 group-hover:underline"
                      dir="auto"
                    >
                      {row.item.label || "(untitled)"}
                    </.link>
                    <div class="font-mono text-[11px] text-stone-400">{row.id}</div>
                  </td>
                  <td class="px-3 py-2">
                    <.chip>
                      {OcrRunnerWeb.PipelineVisibility.label(row.item.pipeline, @current_scope) || "—"}
                    </.chip>
                  </td>
                  <td class="px-3 py-2"><.status_pill status={row.item.status} /></td>
                  <td class="px-3 py-2"><.progress done={row.done} total={row.total} /></td>
                  <td class="px-3 py-2 text-xs tabular-nums text-stone-500">
                    {date(row.item.updated_at)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
