defmodule GlamScribeWeb.ItemLive do
  use GlamScribeWeb, :live_view

  alias GlamScribe.{Library, Models}
  alias GlamScribeWeb.{PipelineVisibility, UserAuth}
  alias GlamScribe.Library.Browse

  # Items can have thousands of pages, so neither the thumbnail strip nor the
  # full-text reader holds them all: each is a stream over a window of canvas
  # indexes, `initial` entries around the current page, grown a `chunk` at a
  # time as the reader nears either end (phx-viewport-top/bottom) and capped
  # at `max` by a stream limit. Navigating outside the window re-centres it.
  # Page text is fetched only for the pages in the full-text window.
  @windows %{
    pages: %{initial: 50, lead: 20, chunk: 30, max: 90},
    ft_pages: %{initial: 15, lead: 3, chunk: 10, max: 40}
  }

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    item = Library.get_item_summary!(id)
    if connected?(socket), do: Library.subscribe(id)

    {total, done} = Browse.page_counts(id)

    {:ok,
     socket
     |> assign(:item, item)
     |> assign(:page_title, item.label || item.id)
     |> assign(:page_count, total)
     |> assign(:done, done)
     |> assign(:index, nil)
     |> assign(:current, nil)
     |> assign(:mode, :regions)
     |> assign(:win, %{pages: nil, ft_pages: nil})
     |> assign(:pipeline_options, pipeline_options())
     |> assign(:reprocess_form, to_form(%{"pipeline" => item.pipeline}, as: :reprocess))
     |> stream_configure(:pages, dom_id: &"thumb-#{&1.id}")
     |> stream_configure(:ft_pages, dom_id: &"ft-page-#{&1.index}")
     |> stream(:pages, [])
     |> stream(:ft_pages, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    n = parse_int(params["page"], 1)
    index = n |> Kernel.-(1) |> max(0) |> min(max(socket.assigns.page_count - 1, 0))
    old = socket.assigns.index

    socket =
      socket
      |> assign(:index, index)
      |> assign(:jump_form, to_form(%{"page" => index + 1}, as: :jump))
      |> assign(:current, load_page(socket.assigns.item.id, index, socket.assigns.page_count))
      |> show_in_window(:pages, index, old)

    socket =
      if socket.assigns.mode == :full,
        do: show_in_window(socket, :ft_pages, index, old),
        else: socket

    {:noreply, socket}
  end

  # ---- page windows ------------------------------------------------------------

  # Make sure `index` is inside the stream's window: re-centre (reset) when it
  # isn't; otherwise re-render the old and new current entries so the
  # "current" highlight moves.
  defp show_in_window(%{assigns: %{page_count: 0}} = socket, _name, _index, _old), do: socket

  defp show_in_window(socket, name, index, old) do
    case socket.assigns.win[name] do
      {first, last} when index >= first and index <= last ->
        if old in [nil, index] do
          socket
        else
          [old, index]
          |> Enum.filter(&(&1 >= first and &1 <= last))
          |> Enum.reduce(socket, &rerender(&2, name, &1))
        end

      _ ->
        %{initial: initial, lead: lead} = @windows[name]
        last = min(max(index - lead, 0) + initial - 1, socket.assigns.page_count - 1)
        load_window(socket, name, max(last - initial + 1, 0), last)
    end
  end

  defp load_window(socket, name, first, last) do
    socket
    |> stream(name, fetch(socket, name, first, last), reset: true)
    |> put_win(name, {first, last})
  end

  defp rerender(socket, name, i) do
    case fetch(socket, name, i, i) do
      [entry] -> stream_insert(socket, name, entry)
      [] -> socket
    end
  end

  defp fetch(socket, :pages, first, last),
    do: Browse.page_summaries(socket.assigns.item.id, first, last)

  defp fetch(socket, :ft_pages, first, last),
    do: Browse.reading_pages(socket.assigns.item.id, first, last)

  defp put_win(socket, name, win), do: update(socket, :win, &Map.put(&1, name, win))

  # grow the window by a chunk at one end; the stream limit drops the far side
  defp extend(socket, name, :after) do
    %{chunk: chunk, max: max} = @windows[name]

    case socket.assigns.win[name] do
      {first, last} when last < socket.assigns.page_count - 1 ->
        new_last = min(last + chunk, socket.assigns.page_count - 1)

        socket
        |> stream(name, fetch(socket, name, last + 1, new_last), at: -1, limit: -max)
        |> put_win(name, {max(first, new_last - max + 1), new_last})

      _ ->
        socket
    end
  end

  defp extend(socket, name, :before) do
    %{chunk: chunk, max: max} = @windows[name]

    case socket.assigns.win[name] do
      {first, last} when first > 0 ->
        new_first = max(first - chunk, 0)
        # inserted one at a time at 0, so feed them last-first
        entries = socket |> fetch(name, new_first, first - 1) |> Enum.reverse()

        socket
        |> stream(name, entries, at: 0, limit: max)
        |> put_win(name, {new_first, min(last, new_first + max - 1)})

      _ ->
        socket
    end
  end

  defp in_window?(socket, name, i) do
    case socket.assigns.win[name] do
      {first, last} -> i >= first and i <= last
      nil -> false
    end
  end

  defp load_page(_item_id, _index, 0), do: nil
  # stored regions/stats are sanitized for display, so bad rows can't crash the page
  defp load_page(item_id, index, _),
    do: item_id |> Library.get_page!(index) |> GlamScribe.PageData.display()

  defp parse_int(nil, d), do: d

  defp parse_int(s, d) do
    case Integer.parse(s) do
      {i, _} -> i
      :error -> d
    end
  end

  @impl true
  def handle_event("nav", %{"dir" => dir}, socket) do
    target = socket.assigns.index + dir

    if target >= 0 and target < socket.assigns.page_count do
      {:noreply, push_patch(socket, to: page_path(socket.assigns.item, target))}
    else
      {:noreply, socket}
    end
  end

  # Full-text scroll-spy: the reader scrolled another page's text into view.
  # Replace the URL (no history entry); the client won't re-scroll.
  def handle_event("spy_page", %{"index" => index}, socket) when is_integer(index) do
    if index != socket.assigns.index and index >= 0 and index < socket.assigns.page_count do
      {:noreply, push_patch(socket, to: page_path(socket.assigns.item, index), replace: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_mode", _, socket) do
    case socket.assigns.mode do
      :regions ->
        {:noreply,
         socket
         |> assign(:mode, :full)
         |> show_in_window(:ft_pages, socket.assigns.index, nil)}

      :full ->
        {:noreply,
         socket
         |> assign(:mode, :regions)
         |> stream(:ft_pages, [], reset: true)
         |> put_win(:ft_pages, nil)}
    end
  end

  # LiveView reports `_overran` when the reader flung past the first entry:
  # start the strip again from page 1.
  def handle_event("thumbs-before", %{"_overran" => true}, socket) do
    last = min(@windows.pages.initial, socket.assigns.page_count) - 1
    {:noreply, if(last >= 0, do: load_window(socket, :pages, 0, last), else: socket)}
  end

  def handle_event("thumbs-before", _, socket), do: {:noreply, extend(socket, :pages, :before)}
  def handle_event("thumbs-after", _, socket), do: {:noreply, extend(socket, :pages, :after)}
  def handle_event("ft-before", _, socket), do: {:noreply, extend(socket, :ft_pages, :before)}
  def handle_event("ft-after", _, socket), do: {:noreply, extend(socket, :ft_pages, :after)}

  def handle_event("jump", %{"jump" => %{"page" => page}}, socket) do
    case Integer.parse(to_string(page)) do
      {n, _} when socket.assigns.page_count > 0 ->
        n = n |> max(1) |> min(socket.assigns.page_count)
        {:noreply, push_patch(socket, to: page_path(socket.assigns.item, n - 1))}

      _ ->
        {:noreply, socket}
    end
  end

  # admins only (the form is hidden from everyone else)
  def handle_event("reprocess", %{"reprocess" => %{"pipeline" => pipeline}}, socket) do
    cond do
      not UserAuth.admin?(socket) ->
        UserAuth.refuse(socket)

      pipeline == "auto" or pipeline in Models.browser_pipelines() ->
        Library.reprocess_item(socket.assigns.item.id, pipeline)

        {:noreply,
         socket
         |> put_flash(
           :info,
           "Offered #{socket.assigns.page_count} pages to volunteers again (#{pipeline})"
         )
         |> assign(:item, Library.get_item_summary!(socket.assigns.item.id))}

      true ->
        {:noreply, put_flash(socket, :error, "Unknown pipeline #{pipeline}")}
    end
  end

  # admins only (the button is hidden from everyone else)
  def handle_event("delete_item", _, socket) do
    if UserAuth.admin?(socket) do
      item = socket.assigns.item

      case Library.delete_item(item.id) do
        {:ok, _} ->
          {:noreply,
           socket
           |> put_flash(:info, "Deleted “#{item.label || item.id}”.")
           |> push_navigate(to: ~p"/")}

        {:error, :not_found} ->
          {:noreply, socket |> put_flash(:error, "Already deleted.") |> push_navigate(to: ~p"/")}
      end
    else
      UserAuth.refuse(socket)
    end
  end

  @impl true
  def handle_info({:page_updated, _item_id, page_id}, socket) do
    summary = Library.get_page_summary!(page_id)
    current = socket.assigns.current
    {total, done} = Browse.page_counts(socket.assigns.item.id)

    socket = assign(socket, page_count: total, done: done)

    socket =
      if in_window?(socket, :pages, summary.canvas_index),
        do: stream_insert(socket, :pages, summary),
        else: socket

    socket =
      if current && current.id == page_id,
        do:
          assign(
            socket,
            :current,
            page_id |> Library.get_page_by_id!() |> GlamScribe.PageData.display()
          ),
        else: socket

    socket =
      if socket.assigns.mode == :full and in_window?(socket, :ft_pages, summary.canvas_index),
        do: stream_insert(socket, :ft_pages, Browse.reading_page(page_id)),
        else: socket

    {:noreply, socket}
  end

  def handle_info({:item_updated, id}, socket) do
    {:noreply, assign(socket, :item, Library.get_item_summary!(id))}
  end

  # deleted (by an admin, maybe in another tab): nothing left to show
  def handle_info({:item_deleted, _id}, socket) do
    {:noreply, socket |> put_flash(:info, "This item was deleted.") |> push_navigate(to: ~p"/")}
  end

  defp page_path(item, index), do: ~p"/items/#{item.id}?page=#{index + 1}"

  defp rtl?(item), do: item.viewing_direction in ["right-to-left", "rightToLeft"]

  # what "Reprocess with" offers: the router, then the models volunteers'
  # browsers run (the only place volunteers read)
  defp pipeline_options do
    [
      {"Router", ["auto"]},
      {"Browser volunteers", Enum.sort(Models.browser_pipelines())}
    ]
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:library} full_bleed>
      <:crumbs>
        <span class="truncate font-medium text-stone-800" dir="auto">{@item.label || @item.id}</span>
        <span
          :if={@item.institution}
          id="item-institution"
          class="hidden shrink-0 items-center gap-1 rounded bg-stone-100 px-1.5 py-0.5 text-xs text-stone-600 sm:inline-flex"
        >
          <.icon name="hero-building-library-mini" class="size-3.5" />
          <span class="sr-only">From</span> {@item.institution.name}
          <span :if={@item.holding} id="item-holding" class="truncate">· {@item.holding}</span>
        </span>
        <%!-- the holding library's own page for the item: readers belong there --%>
        <a
          :if={@item.homepage}
          id="item-homepage"
          href={@item.homepage}
          target="_blank"
          rel="noopener"
          class="inline-flex shrink-0 items-center gap-1 rounded-full bg-amber-50 px-2 py-0.5 text-xs font-medium text-amber-900 ring-1 ring-amber-200 transition hover:bg-amber-100 hover:ring-amber-300"
        >
          View at {(@item.institution && @item.institution.name) || "the library"}
          <.icon name="hero-arrow-top-right-on-square-mini" class="size-3.5" />
        </a>
      </:crumbs>
      <div
        id="item-viewer"
        phx-hook=".ItemViewer"
        data-rtl={to_string(rtl?(@item))}
        data-index={@index}
        class="grid grid-cols-[minmax(0,1fr)] lg:h-[calc(100vh-2.75rem)] lg:grid-cols-[7.5rem_minmax(0,1fr)_minmax(22rem,30rem)]"
      >
        <%!-- phones: the panels stack (image, then text) and the thumbnail
             rail hides; the toolbar's arrows and page box navigate --%>
        <%!-- thumbnails --%>
        <aside
          id="thumbs-panel"
          aria-label="Pages"
          class="hidden overflow-y-auto border-r border-stone-200 bg-stone-100/70 p-2 lg:block"
        >
          <.window_edge
            :if={win_first(@win.pages) > 0}
            id="thumbs-load-before"
            event="thumbs-before"
            label={"Pages 1–#{win_first(@win.pages)}"}
            icon="hero-chevron-up-mini"
          />
          <div
            id="thumbs"
            phx-update="stream"
            phx-viewport-top={win_first(@win.pages) > 0 && "thumbs-before"}
            phx-viewport-bottom={win_last(@win.pages) < @page_count - 1 && "thumbs-after"}
            class="flex flex-col gap-2"
          >
            <.link
              :for={{dom_id, p} <- @streams.pages}
              id={dom_id}
              patch={page_path(@item, p.canvas_index)}
              data-current={p.canvas_index == @index && "true"}
              aria-current={p.canvas_index == @index && "page"}
              aria-label={"Page #{p.canvas_index + 1}#{p.label && " (#{p.label})"}, #{p.status}"}
              class={[
                "group relative block rounded p-1 transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-amber-500",
                if(p.canvas_index == @index,
                  do: "bg-white shadow ring-2 ring-amber-500",
                  else: "hover:bg-white/70"
                )
              ]}
            >
              <% {tw, th} = thumb_size(p.width, p.height) %>
              <img
                src={"#{p.image_service}/full/!150,150/0/default.jpg"}
                width={tw}
                height={th}
                loading="lazy"
                decoding="async"
                alt=""
                class="mx-auto block h-auto max-h-36 w-auto max-w-full bg-stone-200"
              />
              <div class="mt-0.5 flex items-center justify-between gap-1 text-[10px] text-stone-500">
                <span class="truncate">{p.canvas_index + 1} · {p.label}</span>
                <span
                  class={["size-1.5 shrink-0 rounded-full", thumb_dot(p.status)]}
                  title={p.status}
                />
              </div>
            </.link>
          </div>
          <.window_edge
            :if={win_last(@win.pages) < @page_count - 1}
            id="thumbs-load-after"
            event="thumbs-after"
            label={"Pages #{win_last(@win.pages) + 2}–#{@page_count}"}
            icon="hero-chevron-down-mini"
          />
        </aside>

        <%!-- page image --%>
        <section class="flex h-[55vh] min-w-0 flex-col overflow-hidden bg-stone-200/60 lg:h-auto">
          <div class="flex flex-wrap items-center gap-x-3 gap-y-1 border-b border-stone-200 bg-white px-3 py-1.5 text-sm">
            <.link
              :if={@index && @index > 0}
              patch={page_path(@item, @index - 1)}
              id="prev-page"
              class="rounded p-1 text-stone-500 hover:bg-stone-100 hover:text-stone-900"
              title="Previous page (←)"
            >
              <.icon name="hero-chevron-left" class="size-4" />
            </.link>
            <.form
              for={@jump_form}
              id="page-jump"
              phx-submit="jump"
              class="flex items-center gap-1.5 tabular-nums text-stone-600 [&_.fieldset]:mb-0 [&_.fieldset]:p-0"
            >
              <label for="page-jump-input">Page</label>
              <.input
                field={@jump_form[:page]}
                id="page-jump-input"
                type="number"
                inputmode="numeric"
                min="1"
                max={max(@page_count, 1)}
                aria-label={"Page number, of #{@page_count}"}
                class="h-7 w-[4.5rem] rounded border border-stone-300 bg-white px-1.5 text-center text-sm font-semibold text-stone-900 tabular-nums transition [appearance:textfield] hover:border-stone-400 focus:border-amber-500 focus:outline-none focus:ring-2 focus:ring-amber-500/20 [&::-webkit-inner-spin-button]:appearance-none"
              />
              <span>/ {@page_count}</span>
            </.form>
            <.link
              :if={@index && @index < @page_count - 1}
              patch={page_path(@item, @index + 1)}
              id="next-page"
              class="rounded p-1 text-stone-500 hover:bg-stone-100 hover:text-stone-900"
              title="Next page (→)"
            >
              <.icon name="hero-chevron-right" class="size-4" />
            </.link>
            <span :if={@current} class="text-stone-400">{@current.label}</span>
            <span :if={@current} class="ml-auto flex items-center gap-2">
              <.status_pill status={@current.status} />
              <.chip :if={@current.pipeline} id="page-pipeline">
                {PipelineVisibility.label(@current.pipeline, @current_scope)}
              </.chip>
              <.chip
                :if={is_map(@current.route) and @current.route["pipeline"]}
                id="page-route"
                title={route_title(@current.route["pipeline"], @current_scope)}
                class="!font-sans"
              >
                {GlamScribe.PageRouter.describe_reason(@current.route["reason"])}
              </.chip>
              <.chip
                :if={is_map(@current.route) and @current.route["table_kind"] in ["table", "toc"]}
                id="page-table-kind"
                class="!font-sans"
              >
                {if @current.route["table_kind"] == "toc", do: "table of contents", else: "table"}
              </.chip>
              <.chip :if={@current.stats["elapsed_ms"]}>{secs(@current.stats["elapsed_ms"])}</.chip>
              <.chip :if={(@current.stats["flagged"] || 0) > 0} class="!bg-red-50 !text-red-700">
                {@current.stats["flagged"]} flagged
              </.chip>
            </span>
          </div>
          <div class="flex-1 overflow-auto p-4">
            <%= if @current do %>
              <div
                class="mx-auto"
                style={"max-width: calc((100vh - 7rem) * #{(@current.width || 1) / max(@current.height || 1, 1)})"}
              >
                <.page_image
                  id="page-image"
                  image_service={@current.image_service}
                  width={@current.width}
                  height={@current.height}
                  regions={in_reading_order(shown_regions(@current.regions))}
                  alt={@current.label}
                />
              </div>
            <% else %>
              <div class="py-20 text-center text-stone-400">This item has no pages.</div>
            <% end %>
          </div>
        </section>

        <%!-- text panel --%>
        <aside class="flex h-[75vh] min-w-0 flex-col overflow-hidden border-t border-stone-200 bg-white lg:h-auto lg:border-t-0 lg:border-l">
          <div class="space-y-2 border-b border-stone-200 px-3 py-2">
            <div class="flex flex-wrap items-center gap-2">
              <.status_pill status={@item.status} />
              <.progress done={@done} total={@page_count} />
              <div class="ml-auto flex flex-wrap items-center gap-1">
                <button
                  id="toggle-full-text"
                  phx-click="toggle_mode"
                  class={[
                    "inline-flex items-center gap-1 rounded px-2 py-1 text-xs font-medium transition",
                    if(@mode == :full,
                      do: "bg-stone-900 text-white",
                      else: "text-stone-600 ring-1 ring-stone-200 hover:bg-stone-50"
                    )
                  ]}
                >
                  <.icon name="hero-document-text" class="size-3.5" /> Full text
                </button>
                <a
                  id="download-text"
                  href={~p"/items/#{@item.id}/text.txt"}
                  class="inline-flex items-center gap-1 rounded px-2 py-1 text-xs font-medium text-stone-600 ring-1 ring-stone-200 transition hover:bg-stone-50"
                >
                  <.icon name="hero-arrow-down-tray" class="size-3.5" /> .txt
                </a>
                <GlamScribeWeb.DataLinks.item_links item_id={@item.id} />
              </div>
            </div>
            <.form
              :if={admin?(@current_scope)}
              for={@reprocess_form}
              id="reprocess-form"
              phx-submit="reprocess"
              class="flex items-center gap-2"
            >
              <span class="text-xs text-stone-500">Reprocess with</span>
              <select
                name={@reprocess_form[:pipeline].name}
                id="reprocess-pipeline"
                class="rounded border border-stone-300 bg-white px-1.5 py-0.5 font-mono text-xs focus:outline-none focus:ring-2 focus:ring-stone-200"
              >
                {Phoenix.HTML.Form.options_for_select(
                  @pipeline_options,
                  @reprocess_form[:pipeline].value
                )}
              </select>
              <button
                type="submit"
                data-confirm={"Re-run OCR on all #{@page_count} pages?"}
                class="inline-flex items-center gap-1 rounded bg-stone-100 px-2 py-0.5 text-xs font-medium text-stone-700 ring-1 ring-stone-200 transition hover:bg-amber-100 hover:ring-amber-300"
              >
                <.icon name="hero-arrow-path" class="size-3.5" /> Run
              </button>
              <button
                type="button"
                id="delete-item"
                phx-click="delete_item"
                data-confirm={"Delete “#{@item.label || @item.id}” and all #{@page_count} pages, with their readings? This can't be undone; ingest the manifest again to bring it back."}
                class="inline-flex items-center gap-1 rounded px-2 py-0.5 text-xs font-medium text-stone-500 ring-1 ring-stone-200 transition hover:bg-red-50 hover:text-red-700 hover:ring-red-300"
              >
                <.icon name="hero-trash" class="size-3.5" /> Delete
              </button>
              <%!-- the source manifest: admins only, so the page doesn't hand
                   scrapers the holding library's manifest URLs --%>
              <a
                id="source-manifest"
                href={@item.manifest_url}
                target="_blank"
                rel="noopener"
                class="ml-auto text-xs text-stone-400 hover:text-stone-700"
                title="Source IIIF manifest"
              >
                source manifest <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
              </a>
            </.form>
          </div>

          <div id="text-panel" class="flex-1 overflow-y-auto">
            <%= cond do %>
              <% @mode == :full -> %>
                <.window_edge
                  :if={win_first(@win.ft_pages) > 0}
                  id="ft-load-before"
                  event="ft-before"
                  label="Earlier pages"
                  icon="hero-chevron-up-mini"
                />
                <div
                  id="full-text"
                  phx-update="stream"
                  phx-viewport-top={win_first(@win.ft_pages) > 0 && "ft-before"}
                  phx-viewport-bottom={win_last(@win.ft_pages) < @page_count - 1 && "ft-after"}
                  data-current={@index}
                  class={[
                    "flex flex-col",
                    win_last(@win.ft_pages) >= @page_count - 1 && "pb-[60vh]"
                  ]}
                >
                  <section
                    :for={{dom_id, p} <- @streams.ft_pages}
                    id={dom_id}
                    data-page={p.index}
                    class={[
                      "border-l-2 px-4 py-3",
                      if(p.index == @index,
                        do: "border-stone-800 bg-white",
                        else: "border-transparent"
                      )
                    ]}
                  >
                    <.link
                      patch={page_path(@item, p.index)}
                      class="mb-1 block text-[11px] font-medium uppercase tracking-wide text-stone-400 hover:text-stone-700"
                    >
                      {p.label || "page #{p.index + 1}"}
                      <span :if={p.status != "done"} class="normal-case">· {p.status}</span>
                    </.link>
                    <pre
                      phx-no-format
                      dir="auto"
                      class="ocr-text whitespace-pre-wrap break-words text-[15px] text-stone-800"
                    >{p.text}</pre>
                  </section>
                </div>
                <.window_edge
                  :if={win_last(@win.ft_pages) < @page_count - 1}
                  id="ft-load-after"
                  event="ft-after"
                  label="Later pages"
                  icon="hero-chevron-down-mini"
                />
              <% @current == nil -> %>
                <div></div>
              <% @current.status == "error" -> %>
                <div class="m-3 rounded border border-red-200 bg-red-50 p-3 font-mono text-xs text-red-800">
                  {@current.error}
                </div>
              <% (@current.regions || []) == [] and @current.text in [nil, ""] -> %>
                <div class="flex flex-col items-center gap-2 py-16 text-sm text-stone-400">
                  <.icon
                    name={
                      if(@current.status in ~w(queued processing),
                        do: "hero-arrow-path",
                        else: "hero-document"
                      )
                    }
                    class={["size-6", @current.status in ~w(queued processing) && "animate-spin"]}
                  /> No text yet ({@current.status})
                </div>
              <% (@current.regions || []) == [] -> %>
                <div dir="auto" class="ocr-text whitespace-pre-wrap p-4 text-[15px]" phx-no-format>{@current.text}</div>
              <% whole_page_reading?(@current) -> %>
                <%!-- a whole-page model read the page and reported no boxes: the
                     layout model's (stored) weren't used for it, so none are shown --%>
                <div id="whole-page-text">
                  <div class="flex items-center gap-1.5 border-b border-stone-100 px-3 py-2 text-xs text-stone-500">
                    <.icon name="hero-document-text" class="size-4" /> Read as a whole page by
                    <.chip>{PipelineVisibility.label(page_model(@current), @current_scope)}</.chip>
                  </div>
                  <div dir="auto" class="ocr-text whitespace-pre-wrap p-4 text-[15px]" phx-no-format>{@current.text}</div>
                </div>
              <% true -> %>
                <ol id="region-blocks" class="divide-y divide-stone-100">
                  <li
                    :for={
                      {r, i} <- Enum.with_index(in_reading_order(shown_regions(@current.regions)))
                    }
                    id={"block-#{i}"}
                    data-region={i}
                    class="region-block cursor-default px-3 py-2"
                  >
                    <div class="mb-1 flex flex-wrap items-center gap-1.5">
                      <span
                        class="grid h-4 min-w-5 place-items-center rounded-sm px-1 font-mono text-[10px] font-semibold text-white"
                        style={"background-color: #{label_color(r["label"])}"}
                      >
                        {i + 1}
                      </span>
                      <.label_chip label={r["label"] || "?"} />
                      <.chip :if={r["model"]} title={attempts_title(r)}>
                        {r["model"]}<span :if={r["tier"]} class="ml-1 text-stone-400">t{r["tier"]}</span>
                      </.chip>
                      <span
                        :for={f <- flags(r)}
                        class="rounded bg-red-50 px-1.5 py-0.5 font-mono text-[10px] font-medium text-red-700 ring-1 ring-red-200"
                      >
                        {f}
                      </span>
                    </div>
                    <%= if r["text"] in [nil, ""] do %>
                      <div class="text-xs italic text-stone-400">no text ({r["label"]})</div>
                    <% else %>
                      <div
                        dir="auto"
                        class={[
                          "ocr-text whitespace-pre-wrap break-words text-[15px] text-stone-800",
                          label_group(r["label"]) == :title && "font-semibold",
                          label_group(r["label"]) == :furniture && "text-sm text-stone-500"
                        ]}
                        phx-no-format
                      >{r["text"]}</div>
                    <% end %>
                  </li>
                </ol>
            <% end %>
          </div>
        </aside>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ItemViewer">
        export default {
          mounted() {
            this.onKey = (e) => {
              const t = e.target
              if (t && (t.isContentEditable || ["INPUT", "SELECT", "TEXTAREA"].includes(t.tagName))) return
              if (e.metaKey || e.ctrlKey || e.altKey) return
              const rtl = this.el.dataset.rtl === "true"
              let dir = 0
              if (e.key === "ArrowRight") dir = rtl ? -1 : 1
              if (e.key === "ArrowLeft") dir = rtl ? 1 : -1
              if (dir !== 0) { e.preventDefault(); this.pushEvent("nav", {dir}) }
            }
            window.addEventListener("keydown", this.onKey)

            this.hot = null
            this.setHot = (idx) => {
              if (this.hot === idx) return
              this.el.querySelectorAll(".is-hot").forEach(n => n.classList.remove("is-hot"))
              this.hot = idx
              if (idx == null) return
              this.el.querySelectorAll(`.region-box[data-region="${idx}"], .region-block[data-region="${idx}"]`)
                .forEach(n => n.classList.add("is-hot"))
            }
            this.el.addEventListener("mouseover", (e) => {
              const r = e.target.closest("[data-region]")
              this.setHot(r ? r.dataset.region : null)
            })
            this.el.addEventListener("mouseleave", () => this.setHot(null))
            this.el.addEventListener("click", (e) => {
              const g = e.target.closest("svg [data-region]")
              if (!g) return
              const block = this.el.querySelector(`.region-block[data-region="${g.dataset.region}"]`)
              if (block) block.scrollIntoView({block: "center", behavior: "smooth"})
            })
            this.scrollThumb()
            this.syncFullText()
          },
          updated() { this.hot = null; this.scrollThumb(); this.syncFullText() },
          // Full-text mode: keep the text pane and the page image in sync.
          syncFullText() {
            const ft = this.el.querySelector("#full-text")
            if (!ft) { if (this.spy) { this.spy.disconnect(); this.spy = null; this.ftEl = null }; return }
            const panel = this.el.querySelector("#text-panel")
            const cur = ft.dataset.current
            // page changed by nav/thumbnail/arrow keys (not by our own scrolling): jump to it
            if (cur !== this.lastSpied && cur !== this.lastShown) {
              const sec = ft.querySelector(`#ft-page-${cur}`)
              if (sec) { this.programmatic = true; sec.scrollIntoView({block: "start"}); setTimeout(() => this.programmatic = false, 150) }
            }
            this.lastShown = cur
            if (this.ftEl === ft) { this.observeSections(ft); return }
            if (this.spy) this.spy.disconnect()
            this.ftEl = ft
            this.observed = new WeakSet()
            // the section crossing the top third of the panel is the "current" page
            this.spy = new IntersectionObserver((entries) => {
              if (this.programmatic) return
              const vis = entries.filter(e => e.isIntersecting)
              if (!vis.length) return
              const top = vis.sort((a, b) => a.boundingClientRect.top - b.boundingClientRect.top)[0]
              const idx = top.target.dataset.page
              if (idx !== this.lastShown) { this.lastSpied = idx; this.lastShown = idx; this.pushEvent("spy_page", {index: parseInt(idx, 10)}) }
            }, {root: panel, rootMargin: "0px 0px -66% 0px", threshold: 0})
            this.observeSections(ft)
          },
          // sections stream in (and out) as the reader scrolls; watch the new ones
          observeSections(ft) {
            ft.querySelectorAll("section[data-page]").forEach(s => {
              if (!this.observed.has(s)) { this.observed.add(s); this.spy.observe(s) }
            })
          },
          // only when the current page changes, so loading more thumbnails
          // while the reader scrolls the strip doesn't yank it back
          scrollThumb() {
            const idx = this.el.dataset.index
            if (idx === this.thumbIdx) return
            const cur = this.el.querySelector('#thumbs [data-current="true"]')
            if (cur) { cur.scrollIntoView({block: "nearest"}); this.thumbIdx = idx }
          },
          destroyed() { window.removeEventListener("keydown", this.onKey); if (this.spy) this.spy.disconnect() }
        }
      </script>
    </Layouts.app>
    """
  end

  defp admin?(scope), do: GlamScribe.Accounts.Scope.admin?(scope)

  defp route_title(pipeline, scope) do
    if PipelineVisibility.public?(pipeline) or admin?(scope),
      do: "Routed to #{GlamScribe.PipelineInfo.tooltip(pipeline)}",
      else: "Routed to #{PipelineVisibility.neutral()}"
  end

  defp thumb_dot("done"), do: "bg-emerald-500"
  defp thumb_dot("processing"), do: "bg-sky-500 animate-pulse"
  defp thumb_dot("queued"), do: "bg-amber-400"
  defp thumb_dot("error"), do: "bg-red-500"
  defp thumb_dot(_), do: "bg-stone-300"

  defp win_first({first, _}), do: first
  defp win_first(nil), do: 0

  defp win_last({_, last}), do: last
  defp win_last(nil), do: -1

  # !150,150 best-fit size of a thumbnail, for width/height attrs (no layout shift)
  defp thumb_size(w, h) when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    scale = min(150 / w, 150 / h)
    {max(round(w * scale), 1), max(round(h * scale), 1)}
  end

  defp thumb_size(_, _), do: {100, 150}

  # A button at either end of a windowed list: scrolling there loads more on
  # its own (phx-viewport-*); this is the keyboard/no-scroll way to do it.
  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :label, :string, required: true
  attr :icon, :string, required: true

  defp window_edge(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click={@event}
      class="my-1.5 flex w-full items-center justify-center gap-1 rounded px-1 py-1 text-[10px] font-medium text-stone-500 transition hover:bg-white hover:text-stone-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-amber-500 phx-click-loading:animate-pulse"
    >
      <.icon name={@icon} class="size-3.5 shrink-0" />
      <span class="truncate">{@label}</span>
    </button>
    """
  end

  defp shown_regions(regions), do: GlamScribe.PageData.shown_regions(regions)

  # Text read from the whole page while the regions (layout boxes) carry
  # none of their own: show the page text rather than a list of empty boxes.
  defp whole_page_reading?(page) do
    page.text not in [nil, ""] and
      Enum.all?(page.regions || [], &(&1["text"] in [nil, ""]))
  end

  defp page_model(page) do
    Enum.find_value(page.regions || [], page.pipeline, fn r ->
      r["label"] == "page" && r["model"]
    end)
  end

  # stored attempts are sanitized for display (GlamScribe.PageData.display/1)
  defp attempts_title(r) do
    r
    |> Map.get("attempts", [])
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn a ->
      flags = a |> Map.get("flags", []) |> List.wrap() |> Enum.map(&scalar/1) |> Enum.join(",")

      "t#{scalar(a["tier"])} #{scalar(a["model"])}: #{if a["ok"] == true, do: "ok", else: "rejected"} " <>
        "#{scalar(a["ms"])}ms #{scalar(a["tokens"])}tok #{flags}"
    end)
    |> Enum.join("\n")
  end

  # (load_page/3 sanitizes regions, so attempt values are scalars)
  defp scalar(v) when is_binary(v), do: String.slice(v, 0, 100)
  defp scalar(v), do: to_string(v)
end
