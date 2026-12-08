defmodule GlamScribeWeb.Admin.CollectionsLive do
  @moduledoc """
  Admin: queue a whole digital-collections collection for OCR. Preview a
  collection URL or slug (title and item count), queue it, and follow the
  ingest progress of queued collections.
  """
  use GlamScribeWeb, :live_view

  # refused outside the :admin live_session too; every event checks again
  on_mount {GlamScribeWeb.UserAuth, :require_admin}

  alias GlamScribe.{Collections, DigitalCollections}
  alias GlamScribeWeb.UserAuth
  alias GlamScribe.Library.Collection

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Collections.subscribe()

    collections = Collections.list()

    {:ok,
     socket
     |> assign(:page_title, "Collections")
     |> assign(:form, blank_form())
     |> assign(:preview, nil)
     |> assign(:busy, nil)
     |> assign(:collection_count, length(collections))
     |> stream(:collections, collections)}
  end

  defp blank_form, do: to_form(%{"input" => ""}, as: :collection)

  # ---- events -------------------------------------------------------------------

  @impl true
  def handle_event(event, params, socket) do
    if UserAuth.admin?(socket),
      do: admin_event(event, params, socket),
      else: UserAuth.refuse(socket)
  end

  defp admin_event("validate", %{"collection" => params}, socket) do
    preview =
      case socket.assigns.preview do
        %{input: input} = p -> if input == String.trim(params["input"] || ""), do: p
        nil -> nil
      end

    {:noreply,
     socket |> assign(:form, to_form(params, as: :collection)) |> assign(:preview, preview)}
  end

  defp admin_event("preview", %{"collection" => %{"input" => input} = params}, socket) do
    input = String.trim(input)

    case DigitalCollections.parse_input(input) do
      {:error, reason} ->
        {:noreply, input_error(socket, params, reason)}

      _ ->
        {:noreply,
         socket
         |> assign(:form, to_form(params, as: :collection))
         |> assign(:busy, :preview)
         |> start_async(:preview, fn -> {input, DigitalCollections.resolve(input)} end)}
    end
  end

  defp admin_event("queue", _params, socket) do
    params = socket.assigns.form.params
    input = String.trim(params["input"] || "")

    case {socket.assigns.preview, DigitalCollections.parse_input(input)} do
      {%{input: ^input, collection: resolved}, _} ->
        {:noreply, start_queue(socket, fn -> Collections.queue_resolved(resolved) end)}

      {_, {:error, reason}} ->
        {:noreply, input_error(socket, params, reason)}

      _ ->
        {:noreply, start_queue(socket, fn -> Collections.queue(input) end)}
    end
  end

  defp start_queue(socket, fun) do
    socket |> assign(:busy, :queue) |> start_async(:queue, fun)
  end

  defp input_error(socket, params, reason) do
    socket
    |> assign(:preview, nil)
    |> assign(
      :form,
      to_form(params, as: :collection, errors: [input: {Collections.error_message(reason), []}])
    )
  end

  # ---- async results ------------------------------------------------------------

  @impl true
  def handle_async(:preview, {:ok, {input, {:ok, resolved}}}, socket) do
    {:noreply,
     socket
     |> assign(:busy, nil)
     |> assign(:preview, %{input: input, collection: resolved})}
  end

  def handle_async(:preview, {:ok, {_input, {:error, reason}}}, socket) do
    {:noreply,
     socket
     |> assign(:busy, nil)
     |> assign(:preview, nil)
     |> put_flash(:error, "Preview failed: #{Collections.error_message(reason)}.")}
  end

  def handle_async(:queue, {:ok, {:ok, %Collection{} = c}}, socket) do
    {:noreply,
     socket
     |> assign(:busy, nil)
     |> assign(:preview, nil)
     |> assign(:form, blank_form())
     |> put_flash(:info, "Queued “#{c.title}” (#{plural(c.item_count || 0, "item")}) for OCR.")
     |> upsert(c)}
  end

  def handle_async(:queue, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:busy, nil)
     |> put_flash(:error, "Queueing failed: #{Collections.error_message(reason)}.")}
  end

  def handle_async(_name, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:busy, nil)
     |> put_flash(:error, "Request crashed: #{inspect(reason) |> String.slice(0, 200)}.")}
  end

  @impl true
  def handle_info({:collection_updated, %Collection{} = c}, socket),
    do: {:noreply, upsert(socket, c)}

  defp upsert(socket, c) do
    # new rows go on top; existing ones are replaced in place
    socket
    |> assign(:collection_count, Collections.count())
    |> stream_insert(:collections, c, at: 0)
  end

  # ---- render ---------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:admin}>
      <:crumbs>
        <span class="font-medium text-stone-700">Admin</span>
        <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-stone-300" />
        <span class="font-medium text-stone-900">Collections</span>
      </:crumbs>
      <div class="flex flex-col gap-6">
        <section class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm">
          <h2 class="mb-1 flex items-center gap-2 text-sm font-semibold text-stone-700">
            <.icon name="hero-rectangle-stack" class="size-4" /> Queue a collection
          </h2>
          <p class="mb-3 text-xs text-stone-500">
            A collection URL or slug from
            <a
              href="https://digital-collections.princeton.edu"
              target="_blank"
              rel="noopener"
              class="underline decoration-stone-300 underline-offset-2 hover:text-stone-800"
            >
              digital-collections.princeton.edu
            </a>
            : every item is added and its pages are offered to volunteers. Items already in the
            library are skipped. For a IIIF collection from any other site, use <.link
              navigate={~p"/request"}
              class="underline decoration-stone-300 underline-offset-2 hover:text-stone-800"
            >
              the request page
            </.link>.
          </p>
          <.form
            for={@form}
            id="collection-form"
            phx-change="validate"
            phx-submit="preview"
            class="flex flex-wrap items-start gap-3"
          >
            <div class="min-w-72 flex-1">
              <.input
                field={@form[:input]}
                type="text"
                id="collection-input"
                placeholder="Collection URL or slug"
                autocomplete="off"
                class="w-full rounded-md border border-stone-300 bg-white px-3 py-1.5 text-sm shadow-xs placeholder:text-stone-400 focus:border-stone-500 focus:outline-none focus:ring-2 focus:ring-stone-200"
              />
            </div>
            <div class="fieldset mb-2 flex gap-2">
              <button
                type="submit"
                id="preview-collection"
                disabled={@busy != nil}
                class="inline-flex items-center gap-1.5 rounded-md border border-stone-300 bg-white px-3 py-1.5 text-sm font-medium text-stone-800 shadow-xs transition hover:border-stone-400 hover:bg-stone-50 disabled:cursor-wait disabled:opacity-60"
              >
                <.icon
                  name={if(@busy == :preview, do: "hero-arrow-path", else: "hero-eye")}
                  class={["size-4", @busy == :preview && "animate-spin"]}
                />
                {if @busy == :preview, do: "Looking up…", else: "Preview"}
              </button>
              <button
                type="button"
                id="queue-collection"
                phx-click="queue"
                disabled={@busy != nil}
                class="inline-flex items-center gap-1.5 rounded-md bg-stone-900 px-3 py-1.5 text-sm font-medium text-white shadow-sm transition hover:bg-stone-700 active:scale-[0.98] disabled:cursor-wait disabled:opacity-60"
              >
                <.icon
                  name={if(@busy == :queue, do: "hero-arrow-path", else: "hero-queue-list")}
                  class={["size-4", @busy == :queue && "animate-spin"]}
                />
                {if @busy == :queue, do: "Queueing…", else: "Queue"}
              </button>
            </div>
          </.form>

          <div
            :if={@preview}
            id="collection-preview"
            class="mt-2 flex items-center gap-4 rounded-md border border-amber-200 bg-amber-50/60 px-4 py-3 transition"
          >
            <div class="grid size-10 shrink-0 place-items-center rounded-md bg-amber-100 text-amber-700">
              <.icon name="hero-rectangle-stack" class="size-5" />
            </div>
            <div class="min-w-0 flex-1">
              <div id="preview-title" class="truncate font-semibold text-stone-900" dir="auto">
                {@preview.collection.title}
              </div>
              <div class="font-mono text-[11px] text-stone-500">{@preview.collection.slug}</div>
            </div>
            <div class="text-right">
              <div id="preview-count" class="text-lg font-semibold tabular-nums text-stone-900">
                {number(@preview.collection.item_count)}
              </div>
              <div class="text-[11px] uppercase tracking-wide text-stone-500">items</div>
            </div>
          </div>
        </section>

        <section>
          <div class="mb-2 flex items-baseline justify-between">
            <h1 class="text-lg font-semibold tracking-tight">Queued collections</h1>
            <span id="collection-count" class="text-xs text-stone-500">
              {@collection_count} collections
            </span>
          </div>
          <div class="relative overflow-x-auto rounded-lg border border-stone-200 bg-white shadow-sm">
            <table class="w-full text-sm">
              <thead class="border-b border-stone-200 bg-stone-50 text-left text-[11px] uppercase tracking-wide text-stone-500">
                <tr>
                  <th class="px-3 py-2 font-medium">Collection</th>
                  <th class="px-3 py-2 font-medium">Status</th>
                  <th class="px-3 py-2 font-medium">Progress</th>
                  <th class="px-3 py-2 font-medium">New / present / failed</th>
                  <th class="px-3 py-2 font-medium">Updated</th>
                </tr>
              </thead>
              <tbody id="collections" phx-update="stream" class="divide-y divide-stone-100">
                <tr id="collections-empty" class="hidden only:table-row">
                  <td colspan="5" class="px-3 py-10 text-center text-stone-400">
                    No collections queued yet — preview one above.
                  </td>
                </tr>
                <tr
                  :for={{dom_id, c} <- @streams.collections}
                  id={dom_id}
                  class="transition-colors hover:bg-amber-50/40"
                >
                  <td class="max-w-md px-3 py-2">
                    <a
                      href={c.source_url}
                      target="_blank"
                      rel="noopener"
                      class="block truncate font-medium text-stone-900 hover:underline"
                      dir="auto"
                    >
                      {c.title || c.slug}
                    </a>
                    <div class="font-mono text-[11px] text-stone-400">{c.slug}</div>
                    <div :if={c.error} class="mt-0.5 text-xs text-red-600">{c.error}</div>
                  </td>
                  <td class="px-3 py-2"><.status_pill status={c.status} admin /></td>
                  <td class="px-3 py-2">
                    <div class="flex items-center gap-2">
                      <div class="h-1.5 w-32 overflow-hidden rounded-full bg-stone-200">
                        <div
                          class="h-full rounded-full bg-emerald-500 transition-[width] duration-500"
                          style={"width: #{Collection.percent(c)}%"}
                        />
                      </div>
                      <span class="text-xs tabular-nums text-stone-500">
                        {number(Collection.processed(c))}/{number(c.item_count)}
                      </span>
                    </div>
                  </td>
                  <td class="px-3 py-2 text-xs tabular-nums text-stone-600">
                    <span class="text-emerald-700">{number(c.ingested_count)}</span>
                    / <span>{number(c.skipped_count)}</span>
                    /
                    <span class={c.failed_count > 0 && "text-red-600"}>{number(c.failed_count)}</span>
                  </td>
                  <td class="px-3 py-2 text-xs tabular-nums text-stone-500">
                    {date(c.updated_at)}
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

  defp number(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
