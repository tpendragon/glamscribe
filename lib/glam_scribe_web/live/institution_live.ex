defmodule GlamScribeWeb.InstitutionLive do
  @moduledoc """
  An institution's page (`/institutions/:domain`), for the library whose
  items we read: where its data is and how to use it.

    * Its totals, and every finished page of all its items in one download
      (`/institutions/:domain/pages.jsonl(.gz)`, `GlamScribe.CollectionExports`).
    * Its items (most read first, searchable, 50 a page) with each one's
      downloads and IIIF links.
    * "Show the text on your own website": the references to add to its own
      manifests (annotations on each canvas, a search service), filled in
      with one of its own canvases (`?example=` picks the item), so its
      viewers show and search our OCR with no import at all.

  Only approved institutions have a page; any other domain is not found.
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.Institutions

  @impl true
  def mount(%{"domain" => domain}, _session, socket) do
    case Institutions.get_public(domain) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, "We don't have an institution at #{domain}.")
         |> push_navigate(to: ~p"/institutions")}

      inst ->
        {:ok,
         socket
         |> assign(:page_title, inst.name)
         |> assign(:institution, inst)
         |> assign(:totals, Institutions.totals(inst.id))
         |> stream_configure(:items, dom_id: &"item-#{&1.id}")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    inst = socket.assigns.institution
    page = parse_page(params["page"])
    query = params["q"] || ""
    items = Institutions.items(inst.id, page, query)

    example =
      Institutions.example_canvas(inst.id, params["example"]) ||
        Institutions.example_canvas(inst.id)

    {:noreply,
     socket
     |> assign(:page, page)
     |> assign(:query, query)
     |> assign(:search_form, to_form(%{"q" => query}, as: :items))
     |> assign(:more?, length(items) == Institutions.per_page())
     |> assign(:example, example)
     |> stream(:items, items, reset: true)}
  end

  defp parse_page(p) do
    case Integer.parse(to_string(p)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  @impl true
  def handle_event("search", %{"items" => %{"q" => q}}, socket) do
    {:noreply, push_patch(socket, to: here(socket.assigns.institution, %{"q" => q}))}
  end

  defp here(inst, params) do
    params = params |> Enum.reject(fn {_, v} -> v in [nil, "", 1] end) |> Map.new()

    if params == %{},
      do: ~p"/institutions/#{inst.domain}",
      else: ~p"/institutions/#{inst.domain}?#{params}"
  end

  # ---- the references to add to a manifest ------------------------------------

  # percent-encoded as one query value / path segment (encodeURIComponent)
  defp enc(s), do: URI.encode(s, &URI.char_unreserved?/1)

  @doc false
  def canvas_snippet(%{canvas_id: canvas, manifest_url: manifest}) do
    %{
      "id" => canvas,
      "type" => "Canvas",
      "annotations" => [
        %{
          "id" =>
            url(~p"/iiif/annotations") <> "?canvas=#{enc(canvas)}&manifest=#{enc(manifest)}",
          "type" => "AnnotationPage",
          "partOf" => [
            %{
              "id" => url(~p"/iiif/transcription") <> "?manifest=#{enc(manifest)}",
              "type" => "AnnotationCollection",
              "label" => %{"en" => ["OCR (GlamScribe)"]}
            }
          ]
        }
      ]
    }
    |> Jason.encode!(pretty: true)
  end

  @doc false
  def search_snippet(%{manifest_url: manifest}) do
    [
      %{"id" => url(~p"/iiif/search/2") <> "/" <> enc(manifest), "type" => "SearchService2"},
      %{
        "id" => url(~p"/iiif/search/1") <> "/" <> enc(manifest),
        "type" => "SearchService1",
        "profile" => "http://iiif.io/api/search/1/search"
      }
    ]
    |> Jason.encode!(pretty: true)
  end

  defp percent(_, 0), do: 0
  defp percent(done, total), do: min(100, round(done * 100 / total))

  defp count(n), do: n |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:institutions}>
      <div class="mx-auto max-w-5xl space-y-10 py-4">
        <header id="institution-header">
          <p class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
            <span class="h-px w-6 bg-amber-700/60" />
            <.link navigate={~p"/institutions"} class="transition hover:text-amber-950">
              Institutions
            </.link>
          </p>
          <h1 class="font-text text-3xl tracking-tight text-stone-900">{@institution.name}</h1>
          <p class="mt-1 text-sm text-stone-500">{@institution.domain}</p>

          <dl id="institution-totals" class="mt-5 grid grid-cols-2 gap-3 sm:grid-cols-3">
            <div class="rounded-xl border border-stone-200 bg-white px-4 py-3 shadow-sm">
              <dt class="text-xs text-stone-500">Items</dt>
              <dd class="mt-0.5 text-2xl tabular-nums text-stone-900">{count(@totals.items)}</dd>
              <dd class="text-xs text-stone-500">{count(@totals.items_with_text)} with text</dd>
            </div>
            <div class="rounded-xl border border-stone-200 bg-white px-4 py-3 shadow-sm">
              <dt class="text-xs text-stone-500">Pages read</dt>
              <dd class="mt-0.5 text-2xl tabular-nums text-stone-900">
                {count(@totals.pages_done)}
              </dd>
              <dd class="text-xs text-stone-500">of {count(@totals.pages)}</dd>
            </div>
            <div class="col-span-2 rounded-xl border border-stone-200 bg-white px-4 py-3 shadow-sm sm:col-span-1">
              <dt class="text-xs text-stone-500">Progress</dt>
              <dd class="mt-2 h-2 overflow-hidden rounded-full bg-stone-100">
                <div
                  class="h-full rounded-full bg-amber-600 transition-[width] duration-700"
                  style={"width: #{percent(@totals.pages_done, @totals.pages)}%"}
                />
              </dd>
              <dd class="mt-1 text-xs tabular-nums text-stone-500">
                {percent(@totals.pages_done, @totals.pages)}%
              </dd>
            </div>
          </dl>
        </header>

        <section id="institution-downloads" aria-labelledby="downloads-heading" class="space-y-3">
          <h2 id="downloads-heading" class="text-xl font-semibold text-stone-900">
            Everything at once
          </h2>
          <p class="max-w-2xl text-sm leading-relaxed text-stone-600">
            Every page we have read from {@institution.name}'s items, one JSON record per page: its
            text, the text's regions on the image, the canvas and manifest it comes from, and how it
            was read. Updated within about ten minutes of a page being read.
            <.link navigate={~p"/data"} class="text-amber-800 underline-offset-2 hover:underline">
              The record format
            </.link>
          </p>
          <div class="flex flex-wrap gap-2">
            <a
              id="download-institution-gz"
              href={~p"/institutions/#{@institution.domain}/pages.jsonl.gz"}
              class="inline-flex items-center gap-2 rounded-lg bg-stone-900 px-3.5 py-2 text-sm font-medium text-white shadow-sm transition hover:bg-stone-700"
            >
              <.icon name="hero-arrow-down-tray" class="size-4" /> pages.jsonl.gz
            </a>
            <a
              id="download-institution-jsonl"
              href={~p"/institutions/#{@institution.domain}/pages.jsonl"}
              class="inline-flex items-center gap-2 rounded-lg px-3.5 py-2 text-sm font-medium text-stone-700 ring-1 ring-stone-300 transition hover:bg-stone-50"
            >
              pages.jsonl
            </a>
          </div>
        </section>

        <section id="institution-harvest" aria-labelledby="harvest-heading" class="space-y-3">
          <h2 id="harvest-heading" class="text-xl font-semibold text-stone-900">
            Keep a copy up to date
          </h2>
          <p class="max-w-2xl text-sm leading-relaxed text-stone-600">
            If you keep your own copy of the text, you don't need to download everything again
            to stay current. This address lists {@institution.name}'s items whose text is new or
            has changed, with the time of each change, in the IIIF Change Discovery format. A
            scheduled job on your side (nightly, say) can read it, pick out the items that changed
            since it last ran, and fetch only those.
            <.link
              navigate={~p"/data#change-discovery"}
              class="text-amber-800 underline-offset-2 hover:underline"
            >
              How to harvest it
            </.link>
          </p>
          <code
            id="harvest-feed"
            class="block w-fit max-w-full break-all rounded-lg bg-stone-100 px-3 py-2 font-mono text-xs text-stone-800"
          >
            {url(~p"/iiif/discovery/institutions/#{@institution.domain}/collection.json")}
          </code>
        </section>

        <section
          id="institution-embed"
          aria-labelledby="embed-heading"
          class="space-y-4 rounded-2xl border border-amber-200/70 bg-amber-50/40 p-5"
        >
          <div>
            <h2 id="embed-heading" class="text-xl font-semibold text-stone-900">
              Show the text on your own website
            </h2>
            <p class="mt-2 max-w-3xl text-sm leading-relaxed text-stone-700">
              No import needed. Add two things to your own IIIF manifests (Presentation 3) and
              Mirador, the Universal Viewer and Clover show our text over your images, and search
              it, on your website. They use your own canvas ids and manifest addresses, so they
              keep working as we read more, and show nothing for pages we haven't read yet.
            </p>
          </div>

          <%= if @example do %>
            <p id="embed-example" class="text-sm text-stone-600">
              Filled in for
              <.link
                navigate={~p"/items/#{@example.item_id}"}
                class="font-medium text-stone-900 underline-offset-2 hover:underline"
              >
                {@example.label}
              </.link>
              (<span class="break-all font-mono text-xs">{@example.canvas_id}</span>). Choose
              “use as example” on any item below to see it for that one.
            </p>
            <div class="grid grid-cols-[minmax(0,1fr)] gap-4 lg:grid-cols-2">
              <div>
                <h3 class="mb-1.5 text-sm font-semibold text-stone-800">
                  1. On each canvas, an annotation page
                </h3>
                <p class="mb-2 text-xs leading-relaxed text-stone-600">
                  In the canvas's <code>annotations</code>: the canvas id and the manifest's
                  address, each percent-encoded (<code>encodeURIComponent</code>).
                </p>
                <pre
                  id="embed-canvas"
                  class="max-h-80 overflow-auto rounded-lg bg-stone-900 p-3 text-xs leading-relaxed text-stone-100"
                >{canvas_snippet(@example)}</pre>
              </div>
              <div>
                <h3 class="mb-1.5 text-sm font-semibold text-stone-800">
                  2. On the manifest, search services
                </h3>
                <p class="mb-2 text-xs leading-relaxed text-stone-600">
                  In the manifest's <code>service</code>: version 2 for Clover, version 1 for
                  Mirador and the Universal Viewer.
                </p>
                <pre
                  id="embed-search"
                  class="max-h-80 overflow-auto rounded-lg bg-stone-900 p-3 text-xs leading-relaxed text-stone-100"
                >{search_snippet(@example)}</pre>
              </div>
            </div>
            <p class="text-xs text-stone-500">
              More detail, and Presentation 2:
              <.link
                navigate={~p"/data#source-annotations"}
                class="text-amber-800 underline-offset-2 hover:underline"
              >
                referencing our OCR from your manifest
              </.link>
              and <.link
                navigate={~p"/data#search-api"}
                class="text-amber-800 underline-offset-2 hover:underline"
              >
                searching
              </.link>.
            </p>
          <% else %>
            <p id="embed-none" class="text-sm text-stone-600">
              Once we have read a page of one of {@institution.name}'s items, the references for it
              appear here.
            </p>
          <% end %>
        </section>

        <section id="institution-items" aria-labelledby="items-heading" class="space-y-3">
          <div class="flex flex-wrap items-end justify-between gap-3">
            <h2 id="items-heading" class="text-xl font-semibold text-stone-900">Items</h2>
            <.form
              for={@search_form}
              id="items-search"
              phx-change="search"
              phx-submit="search"
              class="w-72"
            >
              <.input
                field={@search_form[:q]}
                type="search"
                placeholder="Find by title or manifest address"
                autocomplete="off"
                phx-debounce="300"
              />
            </.form>
          </div>

          <ul
            id="items"
            phx-update="stream"
            class="divide-y divide-stone-100 rounded-xl border border-stone-200 bg-white shadow-sm"
          >
            <li
              id="items-empty"
              class="hidden px-4 py-6 text-center text-sm text-stone-500 only:block"
            >
              No items found.
            </li>
            <li
              :for={{dom_id, item} <- @streams.items}
              id={dom_id}
              class="flex flex-col gap-2 px-4 py-3 transition-colors hover:bg-stone-50/70 sm:flex-row sm:items-center"
            >
              <div class="min-w-0 flex-1">
                <.link
                  navigate={~p"/items/#{item.id}"}
                  class="block truncate font-medium text-stone-900 underline-offset-2 hover:underline"
                >
                  {item.label}
                </.link>
                <p class="truncate text-xs text-stone-500" title={item.manifest_url}>
                  {item.manifest_url}
                </p>
              </div>
              <div class="w-28 shrink-0 text-xs tabular-nums text-stone-500">
                {item.pages_done} / {item.page_count} pages
              </div>
              <div
                :if={item.pages_done > 0}
                class="flex shrink-0 flex-wrap items-center gap-1.5 text-xs"
              >
                <a
                  href={~p"/items/#{item.id}/pages.jsonl"}
                  class="rounded px-2 py-1 text-stone-600 ring-1 ring-stone-200 transition hover:bg-white hover:text-stone-900"
                >
                  .jsonl
                </a>
                <a
                  href={~p"/items/#{item.id}/text.txt"}
                  class="rounded px-2 py-1 text-stone-600 ring-1 ring-stone-200 transition hover:bg-white hover:text-stone-900"
                >
                  .txt
                </a>
                <a
                  href={~p"/items/#{item.id}/alto.zip"}
                  title="ALTO XML, one file per page"
                  class="rounded px-2 py-1 text-stone-600 ring-1 ring-stone-200 transition hover:bg-white hover:text-stone-900"
                >
                  ALTO
                </a>
                <a
                  href={~p"/items/#{item.id}/hocr.zip"}
                  title="hOCR, one file per page"
                  class="rounded px-2 py-1 text-stone-600 ring-1 ring-stone-200 transition hover:bg-white hover:text-stone-900"
                >
                  hOCR
                </a>
                <a
                  href={~p"/iiif/items/#{item.id}/manifest.json"}
                  target="_blank"
                  rel="noopener"
                  class="rounded px-2 py-1 text-stone-600 ring-1 ring-stone-200 transition hover:bg-white hover:text-stone-900"
                >
                  IIIF
                </a>
                <.link
                  id={"example-#{item.id}"}
                  patch={here(@institution, %{"q" => @query, "page" => @page, "example" => item.id})}
                  class="rounded px-2 py-1 text-amber-800 transition hover:bg-amber-50"
                >
                  use as example
                </.link>
              </div>
            </li>
          </ul>

          <nav
            :if={@page > 1 or @more?}
            id="items-pages"
            class="flex items-center justify-between text-sm"
          >
            <.link
              :if={@page > 1}
              id="items-prev"
              patch={here(@institution, %{"q" => @query, "page" => @page - 1})}
              class="text-stone-700 underline-offset-2 hover:underline"
            >
              ← Previous
            </.link>
            <span class="text-xs text-stone-500">Page {@page}</span>
            <.link
              :if={@more?}
              id="items-next"
              patch={here(@institution, %{"q" => @query, "page" => @page + 1})}
              class="text-stone-700 underline-offset-2 hover:underline"
            >
              Next →
            </.link>
          </nav>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
