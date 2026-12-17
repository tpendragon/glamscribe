defmodule GlamScribeWeb.HighlightsLive do
  @moduledoc """
  Hand-picked pages that read well, from each institution
  (`GlamScribe.Highlights`), with a link to share for each:

    * `/highlights`: all of them, by institution
    * `/highlights/:domain`: one institution's
    * `/highlights/:domain/:slug`: one page, larger, with the rest of its
      institution's below

  Each card shows the scan, why the page is worth a look, a few lines of what
  was read, an honest note on how well, and whether the library had any text
  of its own for it.
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.Highlights

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :institutions, Highlights.institutions())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Highlights")
    |> assign(:institution, nil)
    |> assign(:highlight, nil)
    |> assign(:groups, groups(Highlights.all()))
  end

  defp apply_action(socket, :institution, %{"domain" => domain}) do
    case Highlights.institution(domain) do
      nil ->
        not_found(socket, "We have no highlights from #{domain} yet.")

      inst ->
        socket
        |> assign(:page_title, "Highlights from #{inst.name}")
        |> assign(:institution, inst)
        |> assign(:highlight, nil)
        |> assign(:groups, [{inst, Highlights.for_institution(domain)}])
    end
  end

  defp apply_action(socket, :show, %{"domain" => domain, "slug" => slug}) do
    with %Highlights{domain: ^domain} = h <- Highlights.get(slug),
         inst when inst != nil <- Highlights.institution(domain) do
      socket
      |> assign(:page_title, "#{h.title} · Highlights")
      |> assign(:institution, inst)
      |> assign(:highlight, h)
      |> assign(:more, Enum.reject(Highlights.for_institution(domain), &(&1.slug == slug)))
    else
      _ -> not_found(socket, "That highlight isn't here.")
    end
  end

  defp not_found(socket, message) do
    socket
    |> put_flash(:error, message)
    |> push_navigate(to: ~p"/highlights")
  end

  defp groups(highlights) do
    names = Map.new(Highlights.institutions(), &{&1.domain, &1})

    highlights
    |> Enum.chunk_by(& &1.domain)
    |> Enum.map(fn [h | _] = hs -> {Map.fetch!(names, h.domain), hs} end)
  end

  defp permalink(%Highlights{domain: d, slug: s}), do: ~p"/highlights/#{d}/#{s}"
  defp item_page(%Highlights{item_id: id, page: page}), do: ~p"/items/#{id}?page=#{page}"

  defp source_label(:none), do: "No OCR before"
  defp source_label(:weaker), do: "Better than the old OCR"
  defp source_label(:has), do: "The library has OCR too"

  defp source_text(:none, name),
    do:
      "#{name} has no OCR or transcription of this page: this is the first searchable text of it."

  defp source_text(:weaker, name),
    do: "#{name} has its own OCR of this page; we compared the two, and this reads better."

  defp source_text(:has, name),
    do: "#{name} has its own OCR of this page too; we haven't compared the two."

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:highlights}>
      <div class="mx-auto max-w-6xl py-4">
        <%= if @highlight do %>
          <.single highlight={@highlight} institution={@institution} more={@more} />
        <% else %>
          <.listing groups={@groups} institutions={@institutions} institution={@institution} />
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  # ---- the list -----------------------------------------------------------------

  attr :groups, :list, required: true
  attr :institutions, :list, required: true
  attr :institution, :map, default: nil

  defp listing(assigns) do
    ~H"""
    <header id="highlights-header" class="max-w-3xl">
      <p class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
        <span class="h-px w-6 bg-amber-700/60" />
        <%= if @institution do %>
          <.link navigate={~p"/highlights"} class="transition hover:text-amber-950">
            Highlights
          </.link>
        <% else %>
          Highlights
        <% end %>
      </p>
      <h1 class="font-text text-3xl tracking-tight text-stone-900 sm:text-4xl">
        <%= if @institution do %>
          From {@institution.name}
        <% else %>
          Pages worth a look
        <% end %>
      </h1>
      <p class="mt-3 text-base leading-relaxed text-stone-700">
        <%= if @institution do %>
          Pages from {@institution.name} that volunteers' browsers read well, each checked by eye
          against its scan, slips and all.
          <.link
            id="highlights-institution-link"
            navigate={~p"/institutions/#{@institution.domain}"}
            class="font-medium text-amber-900 underline decoration-amber-300 underline-offset-4 transition hover:decoration-amber-600"
          >
            All of its text and downloads
          </.link>
        <% else %>
          A few pages from each library that volunteers' browsers read well: a Paris bookshop's
          first day, an early Mexican imprint, Melville's notes on a whaler. Each was checked by eye
          against its scan, and we say where the reading slipped. Most had no text at all
          before.
        <% end %>
      </p>
    </header>

    <nav
      id="highlights-institutions"
      aria-label="Institutions"
      class="-mx-1 mt-6 flex flex-wrap gap-1.5"
    >
      <.link
        :for={inst <- @institutions}
        id={"chip-#{inst.domain}"}
        navigate={
          if(@institution && @institution.domain == inst.domain,
            do: ~p"/highlights",
            else: ~p"/highlights/#{inst.domain}"
          )
        }
        aria-current={@institution && @institution.domain == inst.domain && "page"}
        class={[
          "rounded-full border px-3 py-1 text-xs transition",
          if(@institution && @institution.domain == inst.domain,
            do: "border-stone-900 bg-stone-900 text-amber-100",
            else:
              "border-stone-200 bg-white text-stone-600 hover:-translate-y-px hover:border-amber-300 hover:text-stone-900"
          )
        ]}
      >
        {inst.name} <span class="tabular-nums opacity-60">{inst.count}</span>
      </.link>
    </nav>

    <section
      :for={{inst, highlights} <- @groups}
      id={"group-#{inst.domain}"}
      class="mt-10 scroll-mt-16"
    >
      <div :if={!@institution} class="mb-3 flex items-baseline justify-between gap-3">
        <h2 class="font-text text-xl tracking-tight text-stone-900">
          <.link
            navigate={~p"/highlights/#{inst.domain}"}
            class="transition hover:text-amber-900"
          >
            {inst.name}
          </.link>
        </h2>
        <.link
          navigate={~p"/highlights/#{inst.domain}"}
          class="shrink-0 text-xs text-stone-500 transition hover:text-amber-900"
        >
          Link to these <.icon name="hero-link-mini" class="size-3.5" />
        </.link>
      </div>
      <ul class="grid grid-cols-[minmax(0,1fr)] gap-4 sm:grid-cols-2 lg:grid-cols-3">
        <li :for={h <- highlights} id={"highlight-#{h.slug}"}>
          <.card highlight={h} />
        </li>
      </ul>
    </section>
    """
  end

  attr :highlight, Highlights, required: true

  defp card(assigns) do
    ~H"""
    <article class="group relative flex h-full flex-col overflow-hidden rounded-xl border border-stone-200 bg-white shadow-sm transition duration-200 hover:-translate-y-0.5 hover:border-amber-300 hover:shadow-md">
      <div class="relative aspect-[5/3] overflow-hidden bg-stone-100">
        <img
          src={Highlights.thumb_url(@highlight)}
          alt={"Scan of #{@highlight.title}"}
          loading="lazy"
          class="size-full object-cover object-top transition duration-500 group-hover:scale-[1.03]"
        />
        <span class={[
          "absolute left-2 top-2 rounded-full px-2 py-0.5 text-[11px] font-medium shadow-sm backdrop-blur",
          if(@highlight.source == :has,
            do: "bg-white/85 text-stone-600",
            else: "bg-amber-100/90 text-amber-900"
          )
        ]}>
          {source_label(@highlight.source)}
        </span>
      </div>
      <div class="flex flex-1 flex-col p-4">
        <h3 class="font-medium leading-snug text-stone-900 group-hover:text-amber-900">
          <.link
            navigate={permalink(@highlight)}
            class="after:absolute after:inset-0 after:content-['']"
          >
            {@highlight.title}
          </.link>
        </h3>
        <p class="mt-0.5 text-xs text-stone-500">{@highlight.byline}</p>
        <p class="mt-2 line-clamp-3 text-sm leading-relaxed text-stone-700">{@highlight.why}</p>
        <%!-- no whitespace inside: the excerpt's own line breaks are shown --%>
        <blockquote
          class="ocr-text mt-3 line-clamp-4 whitespace-pre-line border-l-2 border-amber-300 pl-3 text-[13px] text-stone-800"
          phx-no-format
        >{@highlight.excerpt}</blockquote>
        <div class="mt-auto flex items-center justify-between gap-2 pt-4 text-xs text-stone-500">
          <span class="relative z-10">
            Read by <.pipeline id={@highlight.pipeline} />
          </span>
          <.link
            href={item_page(@highlight)}
            class="relative z-10 inline-flex items-center gap-1 font-medium text-amber-900 transition hover:text-amber-700"
          >
            Open page <.icon name="hero-arrow-up-right-mini" class="size-3.5" />
          </.link>
        </div>
      </div>
    </article>
    """
  end

  # ---- one page --------------------------------------------------------------------

  attr :highlight, Highlights, required: true
  attr :institution, :map, required: true
  attr :more, :list, required: true

  defp single(assigns) do
    ~H"""
    <article
      id="highlight"
      class="grid grid-cols-[minmax(0,1fr)] gap-8 lg:grid-cols-[minmax(0,5fr)_minmax(0,6fr)]"
    >
      <.link
        href={item_page(@highlight)}
        id="highlight-scan"
        class="group block self-start overflow-hidden rounded-xl border border-stone-200 bg-stone-100 shadow-sm transition hover:shadow-md lg:sticky lg:top-16"
      >
        <img
          src={Highlights.large_url(@highlight)}
          alt={"Scan of #{@highlight.title}"}
          class="w-full transition duration-500 group-hover:scale-[1.01]"
        />
      </.link>

      <div>
        <p class="mb-2 flex flex-wrap items-center gap-2 text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
          <span class="h-px w-6 bg-amber-700/60" />
          <.link navigate={~p"/highlights"} class="transition hover:text-amber-950">
            Highlights
          </.link>
          <span class="text-amber-700/50">/</span>
          <.link
            id="highlight-institution"
            navigate={~p"/highlights/#{@institution.domain}"}
            class="transition hover:text-amber-950"
          >
            {@institution.name}
          </.link>
        </p>
        <h1 class="font-text text-3xl tracking-tight text-stone-900 sm:text-4xl">
          {@highlight.title}
        </h1>
        <p class="mt-1 text-sm text-stone-500">{@highlight.byline}</p>
        <p class="mt-4 text-lg leading-relaxed text-stone-700">{@highlight.why}</p>

        <figure class="mt-6 rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          <figcaption class="mb-3 text-xs font-semibold uppercase tracking-[0.15em] text-stone-500">
            What was read, page {@highlight.page}
          </figcaption>
          <blockquote
            id="highlight-excerpt"
            class="ocr-text whitespace-pre-line text-[15px] text-stone-900"
            phx-no-format
          >{@highlight.excerpt}</blockquote>
        </figure>

        <dl class="mt-6 space-y-4 text-sm leading-relaxed">
          <div id="highlight-reading">
            <dt class="font-medium text-stone-900">How well it read</dt>
            <dd class="mt-0.5 text-stone-700">{@highlight.reading}</dd>
          </div>
          <div id="highlight-source">
            <dt class="flex items-center gap-2 font-medium text-stone-900">
              Before
              <span class={[
                "rounded-full px-2 py-0.5 text-[11px] font-medium",
                if(@highlight.source == :has,
                  do: "bg-stone-100 text-stone-600",
                  else: "bg-amber-100 text-amber-900"
                )
              ]}>
                {source_label(@highlight.source)}
              </span>
            </dt>
            <dd class="mt-0.5 text-stone-700">
              {source_text(@highlight.source, @institution.name)}
            </dd>
          </div>
          <div>
            <dt class="font-medium text-stone-900">Read by</dt>
            <dd class="mt-0.5 text-stone-700">
              <.pipeline id={@highlight.pipeline} />
            </dd>
          </div>
        </dl>

        <div class="mt-8 flex flex-wrap items-center gap-3">
          <.link
            id="highlight-open"
            href={item_page(@highlight)}
            class="inline-flex items-center gap-2 rounded-lg bg-stone-900 px-4 py-2 text-sm font-medium text-amber-50 shadow-sm transition hover:-translate-y-px hover:bg-stone-800 hover:shadow"
          >
            Read the whole page <.icon name="hero-arrow-right-mini" class="size-4" />
          </.link>
          <button
            id="highlight-copy-link"
            type="button"
            phx-hook=".CopyLink"
            class="inline-flex items-center gap-2 rounded-lg border border-stone-300 bg-white px-4 py-2 text-sm text-stone-700 transition hover:-translate-y-px hover:border-amber-300 hover:text-stone-900"
          >
            <.icon name="hero-link-mini" class="size-4" />
            <span data-label>Copy link</span>
          </button>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyLink">
            export default {
              mounted() {
                this.el.addEventListener("click", async () => {
                  const label = this.el.querySelector("[data-label]")
                  try {
                    await navigator.clipboard.writeText(window.location.href)
                    label.textContent = "Copied"
                  } catch (_e) {
                    label.textContent = "Copy the address bar"
                  }
                  clearTimeout(this.timer)
                  this.timer = setTimeout(() => { label.textContent = "Copy link" }, 2000)
                })
              }
            }
          </script>
        </div>
      </div>
    </article>

    <section :if={@more != []} id="highlight-more" class="mt-14">
      <div class="mb-3 flex items-baseline justify-between gap-3">
        <h2 class="font-text text-xl tracking-tight text-stone-900">
          More from {@institution.name}
        </h2>
        <.link navigate={~p"/highlights"} class="text-xs text-stone-500 hover:text-amber-900">
          All highlights
        </.link>
      </div>
      <ul class="grid grid-cols-[minmax(0,1fr)] gap-4 sm:grid-cols-2 lg:grid-cols-3">
        <li :for={h <- @more} id={"highlight-#{h.slug}"}>
          <.card highlight={h} />
        </li>
      </ul>
    </section>
    """
  end
end
