defmodule GlamScribeWeb.InstitutionsLive do
  @moduledoc """
  The institutions whose items we read (`/institutions`), each with how many
  items and pages, linking to its page (`GlamScribeWeb.InstitutionLive`):
  where a library finds its data.
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.Institutions

  @impl true
  def mount(_params, _session, socket) do
    rows = Institutions.list_public()

    {:ok,
     socket
     |> assign(:page_title, "Institutions")
     |> assign(:empty?, rows == [])
     |> stream_configure(:institutions, dom_id: &"institution-#{&1.institution.id}")
     |> stream(:institutions, rows)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:institutions}>
      <div class="mx-auto max-w-5xl py-4">
        <p class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
          <span class="h-px w-6 bg-amber-700/60" /> For libraries, archives and museums
        </p>
        <h1 class="font-text text-3xl tracking-tight text-stone-900">Institutions</h1>
        <p class="mt-3 max-w-2xl text-base leading-relaxed text-stone-700">
          The libraries, archives and museums whose items volunteers are reading. Each one's page has
          all of its text to download, and how to show it on its own website.
        </p>

        <ul
          id="institutions"
          phx-update="stream"
          class="mt-6 grid grid-cols-[minmax(0,1fr)] gap-3 sm:grid-cols-2 lg:grid-cols-3"
        >
          <li id="institutions-empty" class="hidden text-sm text-stone-500 only:block">
            No institutions yet.
          </li>
          <li :for={{dom_id, row} <- @streams.institutions} id={dom_id}>
            <.link
              navigate={~p"/institutions/#{row.institution.domain}"}
              class="group block h-full rounded-xl border border-stone-200 bg-white p-4 shadow-sm transition hover:-translate-y-0.5 hover:border-amber-300 hover:shadow-md"
            >
              <span class="block font-medium text-stone-900 group-hover:text-amber-900">
                {row.institution.name}
              </span>
              <span class="block text-xs text-stone-500">{row.institution.domain}</span>
              <span class="mt-3 block text-xs tabular-nums text-stone-600">
                {plural(row.items, "item")} · {plural(row.pages_done, "page")} finished
              </span>
            </.link>
          </li>
        </ul>
      </div>
    </Layouts.app>
    """
  end
end
