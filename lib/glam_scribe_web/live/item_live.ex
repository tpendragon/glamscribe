defmodule GlamScribeWeb.ItemLive do
  use GlamScribeWeb, :live_view

  alias GlamScribe.{Library, Models, Search}
  alias GlamScribe.Library.Browse
  alias GlamScribe.Search.{Query, Slots}
  alias GlamScribeWeb.{ClientIP, PipelineVisibility, UserAuth}
  alias GlamScribeWeb.Plugs.RateLimit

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
  def mount(%{"id" => id}, session, socket) do
    item = Library.get_item_summary!(id)
    if connected?(socket), do: Library.subscribe(id)

    {total, done} = Browse.page_counts(id)

    {:ok,
     socket
     |> assign(:item, item)
     |> assign(:page_title, item.label || "Untitled")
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
     |> stream(:ft_pages, [])
     |> assign(:client_ip, if(connected?(socket), do: ClientIP.from_socket(socket, session)))
     |> assign_search(nil)
     |> stream_configure(:hits, dom_id: &"hit-#{&1.n}")
     |> stream(:hits, [])}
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

    {:noreply,
     socket
     |> search_for(params["q"])
     |> assign(:hit_n, parse_int(params["hit"], nil))}
  end

  # ---- search ------------------------------------------------------------------

  # Search inside the item (GlamScribe.Search, as the IIIF search endpoints
  # do): `?q=` in the address, so a search can be reloaded or shared, and
  # `&hit=n` the match being looked at. Navigating without `q` keeps the
  # search; only clearing it ends it. Results are a stream, a page of
  # Search.page_size/0 at a time; `hit_boxes` keeps every loaded hit's box by
  # canvas, to mark the page shown.
  defp assign_search(socket, search) do
    socket
    |> assign(:search, search)
    |> assign(:search_form, to_form(%{"q" => (search && search.q) || ""}, as: :search))
    |> assign(:results_open, search != nil)
    |> assign(:hit_boxes, %{})
    |> assign(:hit_n, nil)
  end

  defp search_for(socket, nil), do: socket

  defp search_for(socket, q) do
    q = q |> to_string() |> String.trim()

    case socket.assigns.search do
      _ when q == "" ->
        socket |> assign_search(nil) |> stream(:hits, [], reset: true)

      %{q: ^q} ->
        socket

      _ ->
        socket |> assign_search(%{q: q, status: :loading, total: 0, loaded: 0}) |> run_search(0)
    end
  end

  defp run_search(socket, page) do
    %{item: item, search: search, client_ip: ip} = socket.assigns
    terms = Query.parse(search.q)

    cond do
      terms == [] ->
        socket |> finish_search(0, []) |> stream(:hits, [], reset: true)

      # (handle_params runs again once connected)
      not connected?(socket) ->
        socket

      true ->
        case RateLimit.check_search(ip) do
          :ok ->
            q = search.q

            socket
            |> update(:search, &%{&1 | status: :loading})
            |> start_async(:search, fn ->
              result =
                Slots.run(fn ->
                  Search.ensure_indexed(item)
                  Search.search(item, terms, page)
                end)

              {q, page, result}
            end)

          {:error, _} ->
            update(socket, :search, &%{&1 | status: :limited})
        end
    end
  end

  defp finish_search(socket, total, hits) do
    boxes =
      Enum.reduce(hits, socket.assigns.hit_boxes, fn h, acc ->
        Map.update(acc, h.canvas_index, [{h.n, h.box}], &(&1 ++ [{h.n, h.box}]))
      end)

    socket
    |> update(:search, &%{&1 | status: :done, total: total, loaded: &1.loaded + length(hits)})
    |> assign(:hit_boxes, boxes)
  end

  @impl true
  def handle_async(:search, {:ok, {q, page, {:ok, %{total: total, hits: hits}}}}, socket) do
    if match?(%{q: ^q}, socket.assigns.search) do
      hits =
        hits
        |> Enum.with_index(page * Search.page_size())
        |> Enum.map(fn {h, n} -> Map.put(h, :n, n) end)

      {:noreply,
       socket
       |> finish_search(total, hits)
       |> stream(:hits, hits, reset: page == 0)}
    else
      {:noreply, socket}
    end
  end

  # every search slot taken, the search too slow, or its process gone
  def handle_async(:search, _busy, socket) do
    {:noreply, update(socket, :search, &(&1 && %{&1 | status: :busy}))}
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

  def handle_event("search", %{"search" => %{"q" => q}}, socket) do
    q = String.trim(q)

    if q == "" do
      handle_event("clear_search", %{}, socket)
    else
      %{item: item, index: index} = socket.assigns
      {:noreply, push_patch(socket, to: ~p"/items/#{item.id}?#{[page: index + 1, q: q]}")}
    end
  end

  def handle_event("clear_search", _, socket) do
    {:noreply,
     socket
     |> assign_search(nil)
     |> stream(:hits, [], reset: true)
     |> push_patch(to: page_path(socket.assigns.item, socket.assigns.index))}
  end

  def handle_event("toggle_results", _, socket),
    do: {:noreply, update(socket, :results_open, &(not &1))}

  def handle_event("more_hits", _, %{assigns: %{search: %{status: :done} = search}} = socket) do
    if search.loaded < search.total,
      do: {:noreply, run_search(socket, div(search.loaded, Search.page_size()))},
      else: {:noreply, socket}
  end

  # a search still running, or none: retry the same one
  def handle_event("more_hits", _, %{assigns: %{search: %{} = search}} = socket),
    do: {:noreply, run_search(socket, div(search.loaded, Search.page_size()))}

  def handle_event("more_hits", _, socket), do: {:noreply, socket}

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
           "Offered #{plural(socket.assigns.page_count, "page")} to volunteers again (#{pipeline})."
         )
         |> assign(:item, Library.get_item_summary!(socket.assigns.item.id))}

      true ->
        {:noreply, put_flash(socket, :error, "Unknown pipeline #{pipeline}.")}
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
           |> put_flash(:info, "Deleted “#{item.label || "Untitled"}”.")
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
      {"Automatic (router)", ["auto"]},
      {"Browser models", Enum.sort(Models.browser_pipelines())}
    ]
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :marks, page_marks(assigns))

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      section={:library}
      full_bleed
      footer={false}
    >
      <:crumbs>
        <span class="truncate font-medium text-stone-800" dir="auto">{@item.label || "Untitled"}</span>
        <.link
          :if={@item.institution}
          id="item-institution"
          navigate={~p"/institutions/#{@item.institution.domain}"}
          class="hidden shrink-0 items-center gap-1 rounded bg-stone-100 px-1.5 py-0.5 text-xs text-stone-600 transition hover:bg-stone-200 hover:text-stone-900 sm:inline-flex"
        >
          <.icon name="hero-building-library-mini" class="size-3.5" />
          <span class="sr-only">From</span> {@item.institution.name}
          <span :if={@item.holding} id="item-holding" class="truncate">· {@item.holding}</span>
        </.link>
        <%!-- the holding institution's own page for the item: readers belong there --%>
        <a
          :if={@item.homepage}
          id="item-homepage"
          href={@item.homepage}
          target="_blank"
          rel="noopener"
          class="inline-flex shrink-0 items-center gap-1 rounded-full bg-amber-50 px-2 py-0.5 text-xs font-medium text-amber-900 ring-1 ring-amber-200 transition hover:bg-amber-100 hover:ring-amber-300"
        >
          View at {(@item.institution && @item.institution.name) || "the holding institution"}
          <.icon name="hero-arrow-top-right-on-square-mini" class="size-3.5" />
        </a>
      </:crumbs>
      <div
        id="item-viewer"
        phx-hook=".ItemViewer"
        data-rtl={to_string(rtl?(@item))}
        data-index={@index}
        data-hit={@hit_n}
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
            label={"Pages 1–#{delimit(win_first(@win.pages))}"}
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
              aria-label={"Page #{p.canvas_index + 1}#{p.label && " (#{p.label})"}, #{status_word(p.status)}"}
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
                  title={status_word(p.status)}
                />
              </div>
            </.link>
          </div>
          <.window_edge
            :if={win_last(@win.pages) < @page_count - 1}
            id="thumbs-load-after"
            event="thumbs-after"
            label={"Pages #{delimit(win_last(@win.pages) + 2)}–#{delimit(@page_count)}"}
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
                aria-label={"Page number (of #{delimit(@page_count)})"}
                class="h-7 w-[4.5rem] rounded border border-stone-300 bg-white px-1.5 text-center text-sm font-semibold text-stone-900 tabular-nums transition [appearance:textfield] hover:border-stone-400 focus:border-amber-500 focus:outline-none focus:ring-2 focus:ring-amber-500/20 [&::-webkit-inner-spin-button]:appearance-none"
              />
              <span>of {delimit(@page_count)}</span>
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
              <.status_pill status={@current.status} admin={admin?(@current_scope)} />
              <%!-- readers: which model read the page, by name; admins: the
                   pipeline id and the routing and timing details --%>
              <span
                :if={
                  @current.pipeline not in [nil, "none", "auto"] && @current.status == "done" &&
                    !admin?(@current_scope)
                }
                id="page-pipeline"
                class="text-xs text-stone-500"
              >
                Read by {PipelineVisibility.name(@current.pipeline, @current_scope)}
              </span>
              <.chip :if={@current.pipeline && admin?(@current_scope)} id="page-pipeline">
                {PipelineVisibility.label(@current.pipeline, @current_scope)}
              </.chip>
              <.chip
                :if={admin?(@current_scope) and is_map(@current.route) and @current.route["pipeline"]}
                id="page-route"
                title={"Routed to #{GlamScribe.PipelineInfo.tooltip(@current.route["pipeline"])}"}
                class="!font-sans"
              >
                {GlamScribe.PageRouter.describe_reason(@current.route["reason"])}
              </.chip>
              <.chip
                :if={
                  admin?(@current_scope) and is_map(@current.route) and
                    @current.route["table_kind"] in ["table", "toc"]
                }
                id="page-table-kind"
                class="!font-sans"
              >
                {if @current.route["table_kind"] == "toc", do: "table of contents", else: "table"}
              </.chip>
              <.chip :if={admin?(@current_scope) && @current.stats["elapsed_ms"]}>
                {secs(@current.stats["elapsed_ms"])}
              </.chip>
              <.chip
                :if={admin?(@current_scope) && (@current.stats["flagged"] || 0) > 0}
                class="!bg-red-50 !text-red-700"
              >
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
                  highlights={@marks.boxes}
                  alt={"Page #{@index + 1} of #{@item.label || "Untitled"}"}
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
              <.status_pill status={@item.status} admin={admin?(@current_scope)} />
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
                <GlamScribeWeb.DataLinks.item_links item_id={@item.id} />
              </div>
            </div>
            <.form
              :if={@done > 0}
              for={@search_form}
              id="item-search"
              phx-submit="search"
              role="search"
              class="flex items-center gap-1.5 [&_.fieldset]:mb-0 [&_.fieldset]:flex-1 [&_.fieldset]:p-0"
            >
              <div class="relative flex flex-1 items-center">
                <.icon
                  name="hero-magnifying-glass-mini"
                  class="pointer-events-none absolute left-2 z-10 size-4 text-stone-400"
                />
                <.input
                  field={@search_form[:q]}
                  id="item-search-input"
                  type="search"
                  placeholder="Search this item's text"
                  aria-label="Search this item's text"
                  autocomplete="off"
                  maxlength="200"
                  class="h-8 w-full rounded-md border border-stone-300 bg-white pr-2 pl-8 text-sm text-stone-900 transition placeholder:text-stone-400 hover:border-stone-400 focus:border-amber-500 focus:ring-2 focus:ring-amber-500/20 focus:outline-none"
                />
              </div>
              <button
                type="submit"
                id="item-search-submit"
                class="h-8 rounded-md bg-stone-900 px-3 text-xs font-medium text-white transition hover:bg-stone-700 active:scale-95 phx-submit-loading:opacity-60"
              >
                Search
              </button>
            </.form>
            <div
              :if={@search}
              id="search-summary"
              class="flex items-center gap-2 text-xs text-stone-600"
            >
              <button
                type="button"
                id="toggle-results"
                phx-click="toggle_results"
                aria-expanded={to_string(@results_open)}
                class="inline-flex min-w-0 items-center gap-1 rounded px-1.5 py-0.5 transition hover:bg-amber-50 hover:text-stone-900"
              >
                <.icon
                  name={if(@results_open, do: "hero-chevron-up-mini", else: "hero-list-bullet-mini")}
                  class="size-3.5 shrink-0"
                />
                <span class="truncate">{search_summary(@search)}</span>
              </button>
              <button
                type="button"
                id="clear-search"
                phx-click="clear_search"
                title="Clear search"
                class="ml-auto rounded p-0.5 text-stone-400 transition hover:bg-stone-100 hover:text-stone-700"
              >
                <.icon name="hero-x-mark-mini" class="size-4" /><span class="sr-only">Clear search</span>
              </button>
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
                data-confirm={"Re-run OCR on all #{plural(@page_count, "page")}?"}
                class="inline-flex items-center gap-1 rounded bg-stone-100 px-2 py-0.5 text-xs font-medium text-stone-700 ring-1 ring-stone-200 transition hover:bg-amber-100 hover:ring-amber-300"
              >
                <.icon name="hero-arrow-path" class="size-3.5" /> Run
              </button>
              <button
                type="button"
                id="delete-item"
                phx-click="delete_item"
                data-confirm={"Delete “#{@item.label || "Untitled"}” and all #{plural(@page_count, "page")}, with their readings? This can't be undone; ingest the manifest again to bring it back."}
                class="inline-flex items-center gap-1 rounded px-2 py-0.5 text-xs font-medium text-stone-500 ring-1 ring-stone-200 transition hover:bg-red-50 hover:text-red-700 hover:ring-red-300"
              >
                <.icon name="hero-trash" class="size-3.5" /> Delete
              </button>
              <%!-- the source manifest: admins only, so the page doesn't hand
                   scrapers the holding institution's manifest URLs --%>
              <a
                id="source-manifest"
                href={@item.manifest_url}
                target="_blank"
                rel="noopener"
                class="ml-auto text-xs text-stone-400 hover:text-stone-700"
                title="Source IIIF manifest"
              >
                Source manifest <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
              </a>
            </.form>
          </div>

          <div id="text-panel" class="flex-1 overflow-y-auto">
            <%= cond do %>
              <% @search && @results_open -> %>
                <div id="search-results" aria-live="polite">
                  <div
                    :if={@search.status in [:busy, :limited]}
                    id="search-busy"
                    class="m-3 flex items-center gap-2 rounded border border-amber-200 bg-amber-50 px-3 py-2 text-xs text-amber-900"
                  >
                    <.icon name="hero-clock-mini" class="size-4 shrink-0" />
                    <span class="flex-1">
                      {if @search.status == :limited,
                        do: "That's a lot of searches: wait a minute, then try again.",
                        else: "Search is busy just now."}
                    </span>
                    <button
                      type="button"
                      id="search-retry"
                      phx-click="more_hits"
                      class="rounded bg-white px-2 py-0.5 font-medium ring-1 ring-amber-300 transition hover:bg-amber-100"
                    >
                      Try again
                    </button>
                  </div>
                  <div
                    :if={@search.status == :done and @search.total == 0}
                    id="search-none"
                    class="flex flex-col items-center gap-2 py-16 text-sm text-stone-400"
                  >
                    <.icon name="hero-magnifying-glass" class="size-6" />
                    No matches in the pages read so far
                  </div>
                  <ol id="search-hits" phx-update="stream" class="divide-y divide-stone-100">
                    <li :for={{dom_id, h} <- @streams.hits} id={dom_id}>
                      <.link
                        patch={
                          ~p"/items/#{@item.id}?#{[page: h.canvas_index + 1, q: @search.q, hit: h.n]}"
                        }
                        class="group flex items-baseline gap-3 px-3 py-2 transition hover:bg-amber-50/70 focus-visible:bg-amber-50 focus-visible:outline-none"
                      >
                        <span class="w-10 shrink-0 text-right font-mono text-[11px] text-stone-400 tabular-nums group-hover:text-stone-600">
                          p.&nbsp;{h.canvas_index + 1}
                        </span>
                        <p dir="auto" class="min-w-0 text-sm leading-snug break-words text-stone-500">
                          {h.before}<mark class="rounded-sm bg-amber-200/80 px-0.5 font-medium text-stone-900">{h.match}</mark>{h.after}
                        </p>
                      </.link>
                    </li>
                  </ol>
                  <div
                    :if={@search.status == :loading}
                    id="search-loading"
                    class="flex items-center justify-center gap-2 py-6 text-xs text-stone-400"
                  >
                    <.icon name="hero-arrow-path" class="size-4 animate-spin" /> Searching…
                  </div>
                  <button
                    :if={@search.status == :done and @search.loaded < @search.total}
                    type="button"
                    id="more-hits"
                    phx-click="more_hits"
                    class="my-2 flex w-full items-center justify-center gap-1 py-2 text-xs font-medium text-stone-500 transition hover:bg-stone-50 hover:text-stone-800 phx-click-loading:animate-pulse"
                  >
                    <.icon name="hero-chevron-down-mini" class="size-3.5" />
                    More matches ({delimit(@search.total - @search.loaded)})
                  </button>
                </div>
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
                      {p.label || "Page #{p.index + 1}"}
                      <span :if={p.status != "done"} class="normal-case">
                        · {status_word(p.status)}
                      </span>
                    </.link>
                    <pre
                      phx-no-format
                      dir="auto"
                      class="ocr-text whitespace-pre-wrap break-words text-[15px] text-stone-800"
                    ><.marked text={p.text} /></pre>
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
                <div
                  id="page-error"
                  class="m-3 rounded border border-red-200 bg-red-50 p-3 text-sm text-red-800"
                >
                  We couldn't read this page. It will be offered to volunteers again. <pre
                    :if={admin?(@current_scope) && @current.error}
                    id="page-error-detail"
                    class="mt-2 whitespace-pre-wrap font-mono text-xs"
                  >{@current.error}</pre>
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
                  /> {no_text(@current.status)}
                </div>
              <% (@current.regions || []) == [] -> %>
                <div dir="auto" class="ocr-text whitespace-pre-wrap p-4 text-[15px]" phx-no-format><.marked text={@current.text} words={@marks.words} /></div>
              <% whole_page_reading?(@current) -> %>
                <%!-- a whole-page model read the page and reported no boxes: the
                     layout model's (stored) weren't used for it, so none are shown --%>
                <div id="whole-page-text">
                  <div class="flex items-center gap-1.5 border-b border-stone-100 px-3 py-2 text-xs text-stone-500">
                    <.icon name="hero-document-text" class="size-4" /> Read as a whole page by
                    <%= if admin?(@current_scope) do %>
                      <.chip>{PipelineVisibility.label(page_model(@current), @current_scope)}</.chip>
                    <% else %>
                      {PipelineVisibility.name(page_model(@current), @current_scope)}
                    <% end %>
                  </div>
                  <div dir="auto" class="ocr-text whitespace-pre-wrap p-4 text-[15px]" phx-no-format><.marked text={@current.text} words={@marks.words} /></div>
                </div>
              <% true -> %>
                <ol id="region-blocks" class="divide-y divide-stone-100">
                  <li
                    :for={
                      {r, i} <- Enum.with_index(in_reading_order(shown_regions(@current.regions)))
                    }
                    id={"block-#{i}"}
                    data-region={i}
                    data-hit={@marks.regions[i]}
                    class={[
                      "region-block cursor-default px-3 py-2 transition-colors",
                      @marks.regions[i] == "selected" &&
                        "bg-amber-50 shadow-[inset_3px_0_0_var(--color-amber-500)]",
                      @marks.regions[i] == "hit" && "bg-amber-50/50"
                    ]}
                  >
                    <div class="mb-1 flex flex-wrap items-center gap-1.5">
                      <span
                        class="grid h-4 min-w-5 place-items-center rounded-sm px-1 font-mono text-[10px] font-semibold text-white"
                        style={"background-color: #{label_color(r["label"])}"}
                      >
                        {i + 1}
                      </span>
                      <%= if admin?(@current_scope) do %>
                        <.label_chip label={r["label"] || "?"} />
                        <.chip :if={r["model"]} title={attempts_title(r)}>
                          {r["model"]}<span :if={r["tier"]} class="ml-1 text-stone-400">t{r["tier"]}</span>
                        </.chip>
                      <% else %>
                        <span
                          :if={block_label(r["label"])}
                          class="text-[11px] font-medium text-stone-500"
                        >
                          {block_label(r["label"])}
                        </span>
                      <% end %>
                      <span
                        :for={f <- if(admin?(@current_scope), do: flags(r), else: [])}
                        class="rounded bg-red-50 px-1.5 py-0.5 font-mono text-[10px] font-medium text-red-700 ring-1 ring-red-200"
                      >
                        {f}
                      </span>
                    </div>
                    <%= if r["text"] in [nil, ""] do %>
                      <div class="text-xs italic text-stone-400">
                        {if label_group(r["label"]) == :image,
                          do: "No text in this picture",
                          else: "No text in this block"}
                      </div>
                    <% else %>
                      <div
                        dir="auto"
                        class={[
                          "ocr-text whitespace-pre-wrap break-words text-[15px] text-stone-800",
                          label_group(r["label"]) == :title && "font-semibold",
                          label_group(r["label"]) == :furniture && "text-sm text-stone-500"
                        ]}
                        phx-no-format
                      ><.marked text={r["text"]} words={@marks.words} /></div>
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
          updated() { this.hot = null; this.scrollThumb(); this.syncFullText(); this.scrollHit() },
          // a match picked from the results: bring its box and its text into view
          scrollHit() {
            const key = `${this.el.dataset.index}:${this.el.dataset.hit || ""}`
            if (key === this.hitKey) return
            this.hitKey = key
            if (!this.el.dataset.hit) return
            const box = this.el.querySelector('#page-image .search-hit[data-selected]')
            if (box) box.scrollIntoView({block: "center", inline: "center", behavior: "smooth"})
            const block = this.el.querySelector('.region-block[data-hit="selected"]')
            if (block) block.scrollIntoView({block: "nearest", behavior: "smooth"})
          },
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

  defp mark_parts(text, []), do: [{:text, text}]

  defp mark_parts(text, terms) do
    {parts, at} =
      Enum.reduce(Search.ranges(text, terms), {[], 0}, fn {start, len}, {acc, at} ->
        {[
           {:mark, binary_part(text, start, len)},
           {:text, binary_part(text, at, start - at)} | acc
         ], start + len}
      end)

    Enum.reverse([{:text, binary_part(text, at, byte_size(text) - at)} | parts])
  end

  defp search_summary(%{status: :loading, loaded: 0, q: q}), do: "Searching for “#{q}”…"
  defp search_summary(%{status: s, loaded: 0, q: q}) when s in [:busy, :limited], do: "“#{q}”"
  defp search_summary(%{total: 1, q: q}), do: "1 match for “#{q}”"

  defp search_summary(%{total: total, q: q}) do
    capped = if total >= Search.max_hits(), do: "the first ", else: ""
    "#{capped}#{delimit(total)} matches for “#{q}”"
  end

  # The current page's search marks: the boxes to draw on the image (not a
  # match on a page read whole, whose box is the page), which region blocks
  # hold a match ("selected" for the one picked), and the matched words to
  # mark in the text.
  defp page_marks(%{search: nil}), do: %{boxes: [], regions: %{}, words: []}
  defp page_marks(%{current: nil}), do: %{boxes: [], regions: %{}, words: []}

  defp page_marks(%{current: page, hit_boxes: hit_boxes, hit_n: hit_n} = assigns) do
    hits = Map.get(hit_boxes, page.canvas_index, [])
    regions = in_reading_order(shown_regions(page.regions))

    boxes =
      for {n, {x, y, w, h}} <- hits,
          not whole_page?({x, y, w, h}, page),
          do: %{x: x, y: y, w: w, h: h, selected: n == hit_n}

    region_marks =
      for {n, box} <- hits, box != nil, i = best_region(regions, box), i != nil, reduce: %{} do
        acc -> if n == hit_n, do: Map.put(acc, i, "selected"), else: Map.put_new(acc, i, "hit")
      end

    %{boxes: boxes, regions: region_marks, words: Query.parse(assigns.search.q)}
  end

  defp whole_page?({0, 0, w, h}, %{width: w, height: h}), do: true
  defp whole_page?(_, _), do: false

  # the region a hit's box is (most of): its annotation's region
  defp best_region(regions, {x, y, w, h}) do
    regions
    |> Enum.with_index()
    |> Enum.map(fn {r, i} ->
      [x1, y1, x2, y2] = bbox(r)
      ix = max(min(x + w, x2) - max(x, x1), 0)
      iy = max(min(y + h, y2) - max(y, y1), 0)
      inter = ix * iy
      union = w * h + max(x2 - x1, 0) * max(y2 - y1, 0) - inter
      {if(union > 0, do: inter / union, else: 0), i}
    end)
    |> Enum.filter(fn {iou, _} -> iou > 0.5 end)
    |> Enum.max_by(&elem(&1, 0), fn -> {0, nil} end)
    |> elem(1)
  end

  attr :text, :string, default: nil
  attr :words, :list, default: []

  # `text` with struck-through text (`~~…~~`, GlamScribe.HtmlText.struck/1)
  # drawn struck through, and the search's terms (`words`,
  # GlamScribe.Search.Query.parse/1) marked where the search would match
  # them, in the original spelling
  defp marked(assigns) do
    assigns = assign(assigns, :parts, text_parts(assigns.text || "", assigns.words))

    ~H"""
    {Enum.map(@parts, &part/1)}
    """
  end

  # built as strings, not a template: the text sits in whitespace-pre-wrap
  # blocks, where a template's line breaks and indentation would show
  @del ~s(<del class="text-stone-500 decoration-stone-500/70" title="struck through">)
  @mark ~s(<mark class="rounded-sm bg-amber-200/80 text-inherit">)

  defp part({struck?, kind, s}) do
    {:safe, escaped} = Phoenix.HTML.html_escape(s)
    marked = if kind == :mark, do: [@mark, escaped, "</mark>"], else: escaped
    {:safe, if(struck?, do: [@del, marked, "</del>"], else: marked)}
  end

  @struck ~r/(?<!~)~~(?=[^~\s])(.+?)(?<=[^~\s])~~(?!~)/su

  # [{struck?, :mark | :text, string}], the ~~ marks themselves dropped
  defp text_parts(text, words) do
    @struck
    |> Regex.split(text, include_captures: true)
    |> Enum.flat_map(fn piece ->
      case Regex.run(@struck, piece) do
        [^piece, inner] -> for {k, s} <- mark_parts(inner, words), do: {true, k, s}
        _ -> for {k, s} <- mark_parts(piece, words), do: {false, k, s}
      end
    end)
  end

  defp no_text("queued"), do: "No text yet: waiting for a volunteer"
  defp no_text("processing"), do: "No text yet: being read now"
  defp no_text(_), do: "No text found on this page"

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
