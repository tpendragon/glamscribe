defmodule OcrRunnerWeb.LibraryLive do
  use OcrRunnerWeb, :live_view

  alias OcrRunner.{Library, Models}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Library.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Library")
     |> assign(:form, to_form(%{"input" => "", "pipeline" => "auto"}, as: :ingest))
     |> assign(:ingesting, nil)
     |> assign(:pipeline_options, pipeline_options())
     |> load_items()}
  end

  defp pipeline_options do
    [
      {"auto (router decides)", "auto"}
      | Models.pipelines() |> Map.keys() |> Enum.sort() |> Enum.map(&{&1, &1})
    ]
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
  def handle_event("validate", %{"ingest" => params}, socket) do
    {:noreply, assign(socket, :form, to_form(params, as: :ingest))}
  end

  def handle_event("ingest", %{"ingest" => %{"input" => input} = params}, socket) do
    input = String.trim(input)

    if input == "" do
      {:noreply,
       assign(
         socket,
         :form,
         to_form(params, as: :ingest, errors: [input: {"enter a manifest URL or Figgy id", []}])
       )}
    else
      pipeline = if params["pipeline"] in [nil, "", "auto"], do: nil, else: params["pipeline"]

      {:noreply,
       socket
       |> assign(:ingesting, input)
       |> start_async(:ingest, fn -> safe_ingest(input, pipeline) end)}
    end
  end

  defp safe_ingest(input, pipeline) do
    Library.ingest(input, pipeline: pipeline)
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  @impl true
  def handle_async(:ingest, {:ok, {:ok, item}}, socket) do
    {:noreply,
     socket
     |> assign(:ingesting, nil)
     |> assign(:form, to_form(%{"input" => "", "pipeline" => "auto"}, as: :ingest))
     |> put_flash(
       :info,
       "Ingested “#{item.label || item.id}” — #{item.page_count} pages #{queued_where()}"
     )
     |> load_items()}
  end

  def handle_async(:ingest, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:ingesting, nil)
     |> put_flash(:error, "Ingest failed: #{format_error(reason)}")}
  end

  def handle_async(:ingest, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:ingesting, nil)
     |> put_flash(:error, "Ingest crashed: #{inspect(reason) |> String.slice(0, 200)}")}
  end

  defp format_error(msg) when is_binary(msg), do: msg
  defp format_error({:http, status}), do: "manifest request returned HTTP #{status}"
  defp format_error(other), do: inspect(other) |> String.slice(0, 200)

  @impl true
  def handle_info({:item_updated, _id}, socket), do: {:noreply, load_items(socket)}
  def handle_info({:page_updated, _item_id, _page_id}, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} section={:library}>
      <div class="flex flex-col gap-6">
        <section class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm">
          <h2 class="mb-3 flex items-center gap-2 text-sm font-semibold text-stone-700">
            <.icon name="hero-arrow-down-tray" class="size-4" /> Ingest an item
          </h2>
          <.form
            for={@form}
            id="ingest-form"
            phx-change="validate"
            phx-submit="ingest"
            class="flex flex-wrap items-start gap-3"
          >
            <div class="min-w-72 flex-1">
              <.input
                field={@form[:input]}
                type="text"
                placeholder="IIIF manifest URL, digital-collections URL, or Figgy UUID"
                autocomplete="off"
                class="w-full rounded-md border border-stone-300 bg-white px-3 py-1.5 text-sm shadow-xs placeholder:text-stone-400 focus:border-stone-500 focus:outline-none focus:ring-2 focus:ring-stone-200"
              />
            </div>
            <div class="w-56">
              <.input
                field={@form[:pipeline]}
                type="select"
                options={@pipeline_options}
                class="w-full rounded-md border border-stone-300 bg-white px-2 py-1.5 text-sm shadow-xs focus:border-stone-500 focus:outline-none"
              />
            </div>
            <div class="fieldset mb-2">
              <button
                type="submit"
                id="ingest-submit"
                disabled={@ingesting != nil}
                class="inline-flex items-center gap-1.5 rounded-md bg-stone-900 px-3 py-1.5 text-sm font-medium text-white shadow-sm transition hover:bg-stone-700 disabled:cursor-wait disabled:opacity-60"
              >
                <.icon
                  name={if(@ingesting, do: "hero-arrow-path", else: "hero-plus")}
                  class={["size-4", @ingesting && "animate-spin"]}
                />
                {if @ingesting, do: "Fetching manifest…", else: "Ingest & queue OCR"}
              </button>
            </div>
          </.form>
        </section>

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
                    No items yet — ingest a manifest above.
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
                    <.chip>{row.item.pipeline || "—"}</.chip>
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

  defp queued_where do
    if Library.process_with() == :volunteers,
      do: "offered to volunteers (see Contribute)",
      else: "queued"
  end
end
