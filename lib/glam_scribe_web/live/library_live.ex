defmodule GlamScribeWeb.LibraryLive do
  @moduledoc """
  The public library index: searchable, filterable, keyset-paginated grid of
  items, under a plain-language introduction to the project (this is the
  home page). All state lives in the URL
  (`?q=&status=&lang=&collection=&institution=&sort=&after=|before=`),
  so every view is linkable; form changes `push_patch/2` and `handle_params/3`
  re-queries (see `GlamScribe.Library.Browse`).
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.Library
  alias GlamScribe.Library.Browse

  # how long to coalesce live "item changed" messages before recounting tabs
  @recount_after 1_500

  @status_tabs [
    {nil, "All", :all},
    {"done", "Transcribed", :done},
    {"in_progress", "In progress", :in_progress},
    {"waiting", "Waiting", :waiting}
  ]

  @sort_options [
    {"Recently added", "recent"},
    {"Title A–Z", "title"},
    {"Most complete", "progress"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Library.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Library")
     |> assign(:languages, Browse.languages())
     |> assign(:collections, Library.list_collections())
     |> assign(:institutions, GlamScribe.Institutions.with_items())
     |> assign(:counts, nil)
     |> assign(:counts_key, nil)
     |> assign(:recount_scheduled?, false)
     |> stream_configure(:items, dom_id: &"items-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = Browse.parse(params)
    page = Browse.list(filters)

    {:noreply,
     socket
     |> assign(:filters, filters)
     |> assign(:form, filter_form(filters))
     |> assign(:prev, page.prev)
     |> assign(:next, page.next)
     |> assign(:result_count, length(page.entries))
     |> assign(:visible_ids, MapSet.new(page.entries, & &1.id))
     |> maybe_count(filters)
     |> stream(:items, page.entries, reset: true)}
  end

  # status-tab counts depend on the search and language only, so paging and
  # switching tabs reuse them
  defp maybe_count(socket, filters, force? \\ false) do
    key = {filters.q, filters.lang, filters.collection, filters.institution}

    if force? or socket.assigns.counts_key != key do
      socket |> assign(:counts, Browse.counts(filters)) |> assign(:counts_key, key)
    else
      socket
    end
  end

  defp filter_form(f) do
    to_form(%{
      "q" => f.q,
      "lang" => f.lang || "",
      "collection" => f.collection || "",
      "institution" => f.institution || "",
      "sort" => f.sort,
      "status" => f.status || ""
    })
  end

  @impl true
  def handle_event("filter", params, socket) do
    filters = Browse.parse(params)
    # e.g. a trailing space: nothing changed, so stay on the current page
    if filters == %{socket.assigns.filters | after: nil, before: nil} do
      {:noreply, socket}
    else
      {:noreply, push_patch(socket, to: path(filters))}
    end
  end

  @impl true
  def handle_info({:item_updated, id}, socket) do
    socket =
      if MapSet.member?(socket.assigns.visible_ids, id) do
        case Browse.get_entry(id) do
          nil -> stream_delete_by_dom_id(socket, :items, "items-#{id}")
          entry -> stream_insert(socket, :items, entry)
        end
      else
        socket
      end

    {:noreply, schedule_recount(socket)}
  end

  # its entry is gone, so the update path drops it from the list
  def handle_info({:item_deleted, id}, socket), do: handle_info({:item_updated, id}, socket)

  def handle_info(:recount, socket) do
    {:noreply,
     socket
     |> assign(:recount_scheduled?, false)
     |> maybe_count(socket.assigns.filters, true)}
  end

  def handle_info({:page_updated, _item_id, _page_id}, socket), do: {:noreply, socket}

  defp schedule_recount(%{assigns: %{recount_scheduled?: true}} = socket), do: socket

  defp schedule_recount(socket) do
    Process.send_after(self(), :recount, @recount_after)
    assign(socket, :recount_scheduled?, true)
  end

  defp path(filters) do
    case Browse.to_params(filters) do
      [] -> ~p"/"
      params -> ~p"/?#{params}"
    end
  end

  defp with_filter(filters, changes),
    do: filters |> Map.merge(changes) |> Map.merge(%{after: nil, before: nil})

  defp collection_options(collections),
    do: [
      {"All collections", ""}
      | Enum.map(collections, &{"#{&1.title} (#{delimit(&1.items)})", &1.slug})
    ]

  defp language_options(languages, selected) do
    known = Enum.map(languages, fn {l, n} -> {"#{l} (#{delimit(n)})", l} end)

    extra =
      if selected && not Enum.any?(languages, &(elem(&1, 0) == selected)),
        do: [{selected, selected}],
        else: []

    [{"All languages", ""} | known ++ extra]
  end

  defp institution_options(institutions, selected) do
    known = Enum.map(institutions, &{"#{&1.name} (#{delimit(&1.items)})", &1.domain})

    extra =
      if selected && not Enum.any?(institutions, &(&1.domain == selected)),
        do: [{selected, selected}],
        else: []

    [{"All libraries", ""} | known ++ extra]
  end

  # ---- introduction (the home page) ------------------------------------------------

  # Plain language first; technical terms only in the last, collapsed section.
  defp intro(assigns) do
    ~H"""
    <section
      id="intro"
      aria-labelledby="intro-heading"
      class="relative -mx-4 -mt-6 overflow-hidden border-b border-stone-200 bg-gradient-to-b from-amber-50/80 to-stone-50 px-4 pb-10 pt-10 sm:pt-14"
    >
      <div class="mx-auto max-w-7xl">
        <div class="max-w-3xl">
          <p class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
            <span class="h-px w-6 bg-amber-700/60" /> Free and open to everyone
          </p>
          <h1
            id="intro-heading"
            class="font-text text-3xl leading-tight tracking-tight text-stone-900 sm:text-5xl"
          >
            Turning old pages into text anyone can search
          </h1>
          <div class="mt-4 space-y-3 text-base leading-relaxed text-stone-700 sm:text-lg">
            <p>
              Libraries have put pictures of millions of old books, letters and manuscripts online.
              But a picture of a page can't be searched, copied, translated or read aloud.
            </p>
            <p>
              This project reads those pictures and turns them into text, one page at a time,
              with the help of volunteers. It is for anyone who wants to read, study or share
              these collections: students, teachers, researchers, family historians and the
              simply curious.
            </p>
          </div>
        </div>

        <ul
          id="intro-ways"
          role="list"
          class="mt-8 grid grid-cols-[minmax(0,1fr)] gap-4 md:grid-cols-3"
        >
          <li id="intro-help">
            <.way icon="hero-cpu-chip" title="Lend your computer for a while">
              Open the volunteer page and press Start. While that page stays open, your web
              browser reads pages using your computer's spare power. There is nothing to install,
              and you can stop at any time.
              <:action navigate={~p"/contribute"} id="intro-contribute-link">
                Start helping from your browser
              </:action>
            </.way>
          </li>
          <li id="intro-request">
            <.way icon="hero-building-library" title="Ask for a collection">
              Know of digitized books at a university library? Send us the link. Once we have
              checked the library, its pages join the queue for volunteers to read.
              <:action navigate={~p"/request"} id="intro-request-link">
                Request pages from a university library
              </:action>
            </.way>
          </li>
          <li id="intro-use">
            <.way icon="hero-arrow-down-tray" title="Use the text">
              Every finished page can be read here and downloaded for free. You can use the text
              for research, teaching, accessibility tools or anything else.
              <:action href={~p"/data"} id="intro-data-link">How to download the text</:action>
            </.way>
          </li>
        </ul>

        <details
          id="intro-technical"
          class="group mt-6 max-w-3xl rounded-lg border border-stone-200 bg-white/70 px-4 py-3 text-sm text-stone-700"
        >
          <summary class="cursor-pointer font-medium text-stone-900 marker:text-amber-700">
            For librarians and developers
          </summary>
          <div class="mt-3 space-y-2 leading-relaxed">
            <p>
              We work from IIIF manifests: the standard description of a digitized item that most
              library image servers publish. The text recognition (OCR) runs in volunteers'
              browsers with WebGPU, or on command-line workers, and pages are checked against
              each other and against pages with known text.
            </p>
            <p>
              Anyone may ask us to queue a manifest from a <code class="font-mono">.edu</code>
              website. We fetch nothing from a new institution until an admin has approved its
              domain. Results are published as JSON Lines records and as IIIF annotations on a
              copy of each manifest; see <.link
                href={~p"/data"}
                class="text-amber-900 underline underline-offset-2"
              >the data formats page</.link>.
            </p>
          </div>
        </details>
      </div>
    </section>
    """
  end

  attr :icon, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  slot :action do
    attr :navigate, :string
    attr :href, :string
    attr :id, :string
  end

  defp way(assigns) do
    ~H"""
    <div class="flex h-full flex-col rounded-xl border border-stone-200 bg-white p-5 shadow-sm transition duration-200 hover:-translate-y-0.5 hover:shadow-md">
      <span class="grid size-10 place-items-center rounded-full bg-amber-100 text-amber-800 ring-1 ring-amber-200">
        <.icon name={@icon} class="size-5" />
      </span>
      <h2 class="mt-3 font-text text-xl text-stone-900">{@title}</h2>
      <p class="mt-2 flex-1 text-sm leading-relaxed text-stone-700">{render_slot(@inner_block)}</p>
      <.link
        :for={a <- @action}
        id={a[:id]}
        navigate={a[:navigate]}
        href={a[:href]}
        class="mt-4 inline-flex items-center gap-1 text-sm font-medium text-amber-900 underline decoration-amber-600/50 underline-offset-4 transition hover:decoration-amber-700"
      >
        {render_slot(a)} <.icon name="hero-arrow-right-mini" class="size-4" />
      </.link>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:status_tabs, @status_tabs)
      |> assign(:sort_options, @sort_options)
      |> assign(:filtered?, Browse.filtered?(assigns.filters))

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:library}>
      <div class="flex flex-col gap-6">
        <.intro />

        <header
          id="library-header"
          class="flex flex-wrap items-end justify-between gap-x-8 gap-y-4 border-b border-stone-200 pb-6"
        >
          <div class="max-w-2xl">
            <p class="mb-1 flex items-center gap-2 text-[11px] font-semibold uppercase tracking-[0.2em] text-amber-800">
              <span class="h-px w-6 bg-amber-600/60" /> Reading room
            </p>
            <h2 id="library-heading" class="font-text text-3xl tracking-tight text-stone-900">
              Browse the library
            </h2>
            <p class="mt-2 text-sm leading-relaxed text-stone-600">
              Old books, letters and manuscripts from university libraries. Open any of them to
              read the text next to the pictures of the pages.
            </p>
          </div>
          <div class="flex w-full flex-col items-start gap-3 sm:w-auto sm:items-end">
            <%!-- Admin actions slot: the "Add items" link (for admins, via
                 @current_scope) goes here. --%>
            <div
              :if={GlamScribeWeb.UserAuth.admin?(assigns)}
              id="library-admin-actions"
              class="flex items-center gap-2"
            >
              <.link
                id="library-add-items"
                navigate={~p"/admin"}
                class="inline-flex items-center gap-1 rounded-md border border-stone-300 bg-white px-2.5 py-1.5 text-sm font-medium text-stone-700 shadow-sm transition hover:border-amber-400 hover:text-amber-800 focus-visible:outline-2 focus-visible:outline-amber-500"
              >
                <.icon name="hero-plus" class="size-4" /> Add items
              </.link>
              <.link
                id="library-add-collection"
                navigate={~p"/admin/collections"}
                class="inline-flex items-center gap-1 rounded-md border border-stone-300 bg-white px-2.5 py-1.5 text-sm font-medium text-stone-700 shadow-sm transition hover:border-amber-400 hover:text-amber-800 focus-visible:outline-2 focus-visible:outline-amber-500"
              >
                <.icon name="hero-rectangle-stack" class="size-4" /> Queue a collection
              </.link>
            </div>
            <.overall_progress :if={@counts && @counts.pages > 0} counts={@counts} />
          </div>
        </header>

        <section aria-label="Search and filter" class="flex flex-col gap-4">
          <.form
            for={@form}
            id="library-filters"
            phx-change={JS.push("filter", loading: "#library-results")}
            phx-submit="filter"
            class="grid grid-cols-1 gap-3 sm:grid-cols-[minmax(0,1fr)_12rem_11rem] sm:items-end"
          >
            <div class="flex flex-col gap-1">
              <label
                for="library-search"
                class="text-[11px] font-medium uppercase tracking-wide text-stone-500"
              >
                Search titles
              </label>
              <div class="relative [&_.fieldset]:mb-0 [&_.fieldset]:p-0">
                <span class="pointer-events-none absolute inset-y-0 left-3 z-10 flex items-center text-stone-400">
                  <.icon name="hero-magnifying-glass" class="size-4 phx-change-loading:hidden" />
                  <.icon
                    name="hero-arrow-path"
                    class="hidden size-4 animate-spin text-amber-600 phx-change-loading:inline-block"
                  />
                </span>
                <.input
                  field={@form[:q]}
                  id="library-search"
                  type="search"
                  placeholder="e.g. chronicle, sermons, Ottoman…"
                  autocomplete="off"
                  phx-debounce="300"
                  maxlength="200"
                  class="h-10 w-full rounded-lg border border-stone-300 bg-white pl-9 pr-9 text-sm text-stone-900 shadow-xs transition placeholder:text-stone-400 hover:border-stone-400 focus:border-amber-500 focus:outline-none focus:ring-4 focus:ring-amber-500/15 [&::-webkit-search-cancel-button]:hidden"
                />
                <.link
                  :if={@filters.q != ""}
                  id="clear-search"
                  patch={path(with_filter(@filters, %{q: ""}))}
                  class="absolute inset-y-0 right-2 z-10 my-auto grid size-6 place-items-center rounded text-stone-400 transition hover:bg-stone-100 hover:text-stone-700 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-amber-500"
                  aria-label="Clear search"
                >
                  <.icon name="hero-x-mark" class="size-4" />
                </.link>
              </div>
            </div>
            <div class="flex flex-col gap-1 [&_.fieldset]:mb-0 [&_.fieldset]:p-0">
              <label
                for="library-lang"
                class="text-[11px] font-medium uppercase tracking-wide text-stone-500"
              >
                Language
              </label>
              <.input
                field={@form[:lang]}
                id="library-lang"
                type="select"
                options={language_options(@languages, @filters.lang)}
                class={select_class()}
              />
            </div>
            <div
              :if={@collections != []}
              class="flex flex-col gap-1 [&_.fieldset]:mb-0 [&_.fieldset]:p-0"
            >
              <label
                for="library-collection"
                class="text-[11px] font-medium uppercase tracking-wide text-stone-500"
              >
                Collection
              </label>
              <.input
                field={@form[:collection]}
                id="library-collection"
                type="select"
                options={collection_options(@collections)}
                class={select_class()}
              />
            </div>
            <div
              :if={length(@institutions) > 1 or @filters.institution != nil}
              class="flex flex-col gap-1 [&_.fieldset]:mb-0 [&_.fieldset]:p-0"
            >
              <label
                for="library-institution"
                class="text-[11px] font-medium uppercase tracking-wide text-stone-500"
              >
                Library
              </label>
              <.input
                field={@form[:institution]}
                id="library-institution"
                type="select"
                options={institution_options(@institutions, @filters.institution)}
                class={select_class()}
              />
            </div>
            <div class="flex flex-col gap-1 [&_.fieldset]:mb-0 [&_.fieldset]:p-0">
              <label
                for="library-sort"
                class="text-[11px] font-medium uppercase tracking-wide text-stone-500"
              >
                Sort by
              </label>
              <.input
                field={@form[:sort]}
                id="library-sort"
                type="select"
                options={@sort_options}
                class={select_class()}
              />
            </div>
            <input type="hidden" name="status" value={@filters.status || ""} />
          </.form>

          <div class="flex flex-wrap items-center justify-between gap-3">
            <nav
              id="status-tabs"
              aria-label="Filter by transcription status"
              class="-mx-1 flex flex-wrap gap-1"
            >
              <.link
                :for={{value, label, key} <- @status_tabs}
                id={"status-#{value || "all"}"}
                patch={path(with_filter(@filters, %{status: value}))}
                aria-current={@filters.status == value && "page"}
                class={[
                  "group inline-flex items-center gap-2 rounded-full px-3 py-1.5 text-sm transition focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-amber-500",
                  if(@filters.status == value,
                    do: "bg-stone-900 text-white shadow-sm",
                    else: "text-stone-600 hover:bg-stone-200/60 hover:text-stone-900"
                  )
                ]}
              >
                <span :if={key != :all} class={["size-2 rounded-full", state_dot(key)]} />
                {label}
                <span
                  :if={@counts}
                  class={[
                    "rounded-full px-1.5 text-[11px] tabular-nums",
                    if(@filters.status == value,
                      do: "bg-white/15 text-stone-100",
                      else: "bg-stone-200/70 text-stone-500"
                    )
                  ]}
                >
                  {delimit(Map.fetch!(@counts, key))}
                </span>
              </.link>
            </nav>
            <.link
              :if={@filtered?}
              id="clear-filters"
              patch={
                path(%{
                  @filters
                  | q: "",
                    status: nil,
                    lang: nil,
                    collection: nil,
                    institution: nil,
                    after: nil,
                    before: nil
                })
              }
              class="inline-flex items-center gap-1 rounded text-xs font-medium text-stone-500 underline decoration-stone-300 underline-offset-4 transition hover:text-stone-900 hover:decoration-stone-500 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-amber-500"
            >
              <.icon name="hero-x-mark-mini" class="size-3.5" /> Clear filters
            </.link>
          </div>
        </section>

        <section
          id="library-results"
          aria-label="Items"
          class="transition-opacity duration-200 phx-change-loading:opacity-50 phx-click-loading:opacity-50"
        >
          <p :if={@counts} id="results-summary" class="sr-only" aria-live="polite">
            {delimit(matching(@counts, @filters))} items
          </p>
          <div
            :if={@result_count == 0 and not @filtered?}
            id="library-empty"
            class="flex flex-col items-center gap-3 rounded-xl border border-dashed border-stone-300 bg-white/60 px-6 py-20 text-center"
          >
            <span class="grid size-12 place-items-center rounded-full bg-amber-50 text-amber-700 ring-1 ring-amber-200">
              <.icon name="hero-book-open" class="size-6" />
            </span>
            <h3 class="font-text text-xl text-stone-900">The shelves are empty</h3>
            <p class="max-w-sm text-sm text-stone-500">
              No items have been added to the library yet. Check back soon.
            </p>
          </div>

          <div
            :if={@result_count == 0 and @filtered?}
            id="no-results"
            class="flex flex-col items-center gap-3 rounded-xl border border-dashed border-stone-300 bg-white/60 px-6 py-20 text-center"
          >
            <span class="grid size-12 place-items-center rounded-full bg-stone-100 text-stone-500 ring-1 ring-stone-200">
              <.icon name="hero-magnifying-glass" class="size-6" />
            </span>
            <h3 class="font-text text-xl text-stone-900">Nothing matches</h3>
            <p class="max-w-sm text-sm text-stone-500">
              <%= if @filters.q != "" do %>
                No titles contain “<span dir="auto" class="font-medium text-stone-700">{@filters.q}</span>”
                with these filters.
              <% else %>
                No items have these filters.
              <% end %>
            </p>
            <.link
              patch={
                path(%{
                  @filters
                  | q: "",
                    status: nil,
                    lang: nil,
                    collection: nil,
                    institution: nil,
                    after: nil,
                    before: nil
                })
              }
              class="mt-1 inline-flex items-center gap-1.5 rounded-lg bg-stone-900 px-3 py-1.5 text-sm font-medium text-white shadow-sm transition hover:bg-stone-700 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-amber-500 focus-visible:ring-offset-2"
            >
              Show all items
            </.link>
          </div>

          <ul
            id="items"
            phx-update="stream"
            role="list"
            class="grid grid-cols-2 gap-x-4 gap-y-8 sm:grid-cols-3 sm:gap-x-5 lg:grid-cols-4 xl:grid-cols-6"
          >
            <li
              :for={{dom_id, e} <- @streams.items}
              id={dom_id}
              class="group relative flex min-w-0 flex-col"
            >
              <.item_card entry={e} />
            </li>
          </ul>

          <nav
            :if={@prev || @next}
            id="library-pagination"
            aria-label="Pagination"
            class="mt-10 flex items-center justify-between border-t border-stone-200 pt-5"
          >
            <.page_link id="page-prev" to={@prev && path(%{@filters | before: @prev, after: nil})}>
              <.icon name="hero-arrow-left-mini" class="size-4" /> Previous
            </.page_link>
            <span class="text-xs tabular-nums text-stone-500">
              {delimit(@result_count)} shown<span :if={@counts}> of {delimit(
                matching(@counts, @filters)
              )}</span>
            </span>
            <.page_link id="page-next" to={@next && path(%{@filters | after: @next, before: nil})}>
              Next <.icon name="hero-arrow-right-mini" class="size-4" />
            </.page_link>
          </nav>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp select_class,
    do:
      "h-10 w-full cursor-pointer rounded-lg border border-stone-300 bg-white px-3 text-sm text-stone-800 shadow-xs transition hover:border-stone-400 focus:border-amber-500 focus:outline-none focus:ring-4 focus:ring-amber-500/15"

  defp matching(counts, %{status: "done"}), do: counts.done
  defp matching(counts, %{status: "in_progress"}), do: counts.in_progress
  defp matching(counts, %{status: "waiting"}), do: counts.waiting
  defp matching(counts, _), do: counts.all

  attr :id, :string, required: true
  attr :to, :string, default: nil
  slot :inner_block, required: true

  defp page_link(%{to: nil} = assigns) do
    ~H"""
    <span
      id={@id}
      aria-disabled="true"
      class="inline-flex cursor-not-allowed items-center gap-1.5 rounded-lg px-3 py-2 text-sm text-stone-300"
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp page_link(assigns) do
    ~H"""
    <.link
      id={@id}
      patch={@to}
      phx-page-loading
      class="inline-flex items-center gap-1.5 rounded-lg px-3 py-2 text-sm font-medium text-stone-700 ring-1 ring-stone-200 transition hover:bg-white hover:shadow-sm hover:ring-stone-300 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-amber-500"
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  attr :counts, :map, required: true

  defp overall_progress(assigns) do
    assigns = assign(assigns, :pct, assigns.counts.pages_done / assigns.counts.pages * 100)

    ~H"""
    <div id="library-totals" class="w-full sm:w-64 sm:text-right">
      <p class="text-xs text-stone-500">
        <span class="font-text text-lg text-stone-900 tabular-nums">
          {delimit(@counts.pages_done)}
        </span>
        of {delimit(@counts.pages)} pages transcribed
      </p>
      <div
        class="mt-1.5 h-1.5 overflow-hidden rounded-full bg-stone-200"
        role="progressbar"
        aria-label="Pages transcribed"
        aria-valuemin="0"
        aria-valuemax={@counts.pages}
        aria-valuenow={@counts.pages_done}
      >
        <div
          class="h-full rounded-full bg-gradient-to-r from-amber-400 to-emerald-500 transition-[width] duration-700"
          style={"width: #{@pct}%"}
        />
      </div>
    </div>
    """
  end

  # ---- item card -----------------------------------------------------------------

  # IIIF thumbnail box (CSS px); a 2x variant goes in srcset
  @thumb_w 200
  @thumb_h 250

  attr :entry, :map, required: true

  defp item_card(assigns) do
    e = assigns.entry
    {w, h} = thumb_size(e.thumb_width, e.thumb_height)

    assigns =
      assign(assigns,
        tw: w,
        th: h,
        pct: progress_pct(e),
        byline: [e.creator, e.date] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
      )

    ~H"""
    <.link
      navigate={~p"/items/#{@entry.id}"}
      class="block rounded-lg outline-none focus-visible:ring-2 focus-visible:ring-amber-500 focus-visible:ring-offset-4 focus-visible:ring-offset-stone-50"
    >
      <div class="relative aspect-[4/5] overflow-hidden rounded-lg bg-gradient-to-b from-stone-100 to-stone-200/70 ring-1 ring-stone-200 transition duration-300 group-hover:shadow-lg group-hover:shadow-stone-300/40 group-hover:ring-stone-300">
        <div class="absolute inset-0 flex items-center justify-center px-4 pb-5 pt-9">
          <img
            :if={@entry.thumb}
            src={thumb_url(@entry.thumb, 1)}
            srcset={"#{thumb_url(@entry.thumb, 2)} 2x"}
            width={@tw}
            height={@th}
            loading="lazy"
            decoding="async"
            alt=""
            class="h-auto max-h-full w-auto max-w-full bg-stone-300/50 shadow-[0_1px_2px_rgba(41,37,36,.12),0_6px_14px_-6px_rgba(41,37,36,.35)] transition duration-500 ease-out group-hover:-translate-y-1 group-hover:rotate-[-0.6deg]"
          />
          <.icon :if={!@entry.thumb} name="hero-book-open" class="size-10 text-stone-300" />
        </div>
        <.state_badge entry={@entry} pct={@pct} />
        <div
          class="absolute inset-x-0 bottom-0 h-1 bg-stone-300/60"
          role="progressbar"
          aria-label="Pages transcribed"
          aria-valuemin="0"
          aria-valuemax={@entry.page_count}
          aria-valuenow={@entry.pages_done}
        >
          <div
            class={[
              "h-full transition-[width] duration-700",
              if(@entry.ocr_state == "done", do: "bg-emerald-500", else: "bg-amber-500")
            ]}
            style={"width: #{@pct}%"}
          />
        </div>
      </div>
      <h3
        dir="auto"
        class="mt-3 line-clamp-2 font-text text-[15px] leading-snug text-stone-900 decoration-amber-500/60 underline-offset-2 group-hover:underline"
      >
        {@entry.label || "Untitled"}
      </h3>
    </.link>
    <p
      :if={@entry.institution}
      id={"institution-#{@entry.id}"}
      class="mt-1 flex items-center gap-1 truncate text-xs text-stone-600"
    >
      <.icon name="hero-building-library-mini" class="size-3.5 shrink-0 text-stone-500" />
      <span class="sr-only">From</span>
      {@entry.institution}
    </p>
    <p :if={@byline != ""} dir="auto" class="mt-1 truncate text-xs text-stone-500">{@byline}</p>
    <div class="mt-1.5 flex items-center justify-between gap-2 text-[11px] text-stone-500">
      <span class="tabular-nums">
        {page_line(@entry)}
      </span>
      <span
        :if={@entry.languages not in [nil, []]}
        class="truncate rounded bg-stone-100 px-1.5 py-0.5 text-stone-600"
        title={Enum.join(@entry.languages, ", ")}
      >
        {hd(@entry.languages)}<span :if={length(@entry.languages) > 1}> +{length(@entry.languages) - 1}</span>
      </span>
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :pct, :float, required: true

  defp state_badge(assigns) do
    ~H"""
    <span class={[
      "absolute left-2 top-2 inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-semibold uppercase tracking-wide shadow-sm ring-1 ring-inset backdrop-blur",
      case @entry.ocr_state do
        "done" -> "bg-emerald-50/90 text-emerald-800 ring-emerald-200"
        "in_progress" -> "bg-amber-50/90 text-amber-800 ring-amber-200"
        _ -> "bg-white/80 text-stone-500 ring-stone-200"
      end
    ]}>
      <%= case @entry.ocr_state do %>
        <% "done" -> %>
          <.icon name="hero-check-mini" class="size-3" /> Transcribed
        <% "in_progress" -> %>
          <span class="size-1.5 animate-pulse rounded-full bg-amber-500" />
          {pct_label(@pct)}
        <% _ -> %>
          Waiting
      <% end %>
    </span>
    """
  end

  defp state_dot(:done), do: "bg-emerald-500"
  defp state_dot(:in_progress), do: "bg-amber-500"
  defp state_dot(:waiting), do: "bg-stone-300"

  defp progress_pct(%{page_count: total, pages_done: done}) when total > 0 and done > 0,
    do: max(done / total * 100, 2.0)

  defp progress_pct(_), do: 0.0

  defp pct_label(pct), do: "#{trunc(pct)}%"

  defp page_line(%{page_count: 1, pages_done: 1}), do: "1 page"
  defp page_line(%{page_count: total, ocr_state: "done"}), do: "#{delimit(total)} pages"
  defp page_line(%{page_count: 1}), do: "1 page"

  defp page_line(%{page_count: total, pages_done: 0}), do: "#{delimit(total)} pages"

  defp page_line(%{page_count: total, pages_done: done}),
    do: "#{delimit(done)} of #{delimit(total)} pages"

  defp thumb_url(service, scale),
    do: "#{service}/full/!#{@thumb_w * scale},#{@thumb_h * scale}/0/default.jpg"

  # the IIIF best-fit (!w,h) size of the thumbnail, for width/height attrs
  defp thumb_size(w, h) when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    scale = min(@thumb_w / w, @thumb_h / h)
    {max(round(w * scale), 1), max(round(h * scale), 1)}
  end

  defp thumb_size(_, _), do: {@thumb_w, @thumb_h}

  @doc false
  def delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  def delimit(_), do: "0"
end
