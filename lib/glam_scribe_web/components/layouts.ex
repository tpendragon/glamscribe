defmodule GlamScribeWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use GlamScribeWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  attr :section, :atom,
    default: nil,
    doc:
      ":library, :highlights, :institutions, :evals, :models, :contribute or :admin; highlights the nav"

  attr :full_bleed, :boolean, default: false, doc: "skip the max-width content wrapper"

  attr :footer, :boolean,
    default: true,
    doc: "show the site footer (not under full-height viewers)"

  slot :inner_block, required: true
  slot :crumbs, doc: "breadcrumb trail shown next to the brand"

  def app(assigns) do
    ~H"""
    <%!-- a full-height column, so the footer sits at the bottom of the
         screen when the page is short --%>
    <div id="page-shell" class="flex min-h-dvh flex-col">
      <header class="sticky top-0 z-30 border-b border-stone-200 bg-white/90 backdrop-blur">
        <%!-- phones: icon-only nav and no wordmark, and the breadcrumb truncates,
           so the bar never sets the page wider than the screen --%>
        <div class="flex h-11 min-w-0 items-center gap-2 px-3 sm:gap-4 sm:px-4">
          <.link
            navigate={~p"/"}
            class="flex shrink-0 items-center gap-2 font-semibold tracking-tight"
            aria-label="GlamScribe"
          >
            <span class="grid size-6 place-items-center rounded bg-stone-900 text-[11px] font-bold text-amber-300">
              Aa
            </span>
            <span class="hidden text-sm sm:inline">GlamScribe</span>
          </.link>
          <nav id="main-nav" class="flex shrink-0 items-center gap-0.5 text-sm sm:gap-1">
            <.nav_link navigate={~p"/"} active={@section == :library} icon="hero-book-open">
              Library
            </.nav_link>
            <.nav_link
              navigate={~p"/contribute"}
              active={@section == :contribute}
              icon="hero-user-group"
            >
              Contribute
            </.nav_link>
            <.nav_link
              id="nav-highlights"
              navigate={~p"/highlights"}
              active={@section == :highlights}
              icon="hero-sparkles"
              title="Pages worth a look, from each library"
            >
              Highlights
            </.nav_link>
            <.nav_link
              navigate={~p"/institutions"}
              active={@section == :institutions}
              icon="hero-building-library"
            >
              Institutions
            </.nav_link>
            <.nav_link
              navigate={~p"/evals"}
              active={@section == :evals}
              icon="hero-chart-bar"
              title="How accurately each model reads, tested on pages whose text we know"
            >
              Accuracy
            </.nav_link>
            <.nav_link navigate={~p"/models"} active={@section == :models} icon="hero-cpu-chip">
              Models
            </.nav_link>
            <.nav_link
              :if={admin?(@current_scope)}
              id="nav-admin"
              navigate={~p"/admin"}
              active={@section == :admin}
              icon="hero-wrench-screwdriver"
            >
              Admin
            </.nav_link>
            <%!-- Oban Web: its own live_session, so a full page load --%>
            <.nav_link
              :if={admin?(@current_scope)}
              id="nav-jobs"
              navigate="/oban"
              active={false}
              icon="hero-queue-list"
            >
              Jobs
            </.nav_link>
          </nav>
          <div
            :if={@crumbs != []}
            id="crumbs"
            class="flex min-w-0 items-center gap-1 text-sm text-stone-500 sm:gap-2"
          >
            <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-stone-300" />
            <div class="flex min-w-0 items-center gap-2 truncate">{render_slot(@crumbs)}</div>
          </div>
          <div id="session-links" class="ml-auto flex shrink-0 items-center gap-1 text-sm sm:gap-3">
            <%= if admin?(@current_scope) do %>
              <span id="admin-email" class="hidden text-xs text-stone-500 sm:inline">
                {@current_scope.email}
              </span>
              <.link
                id="sign-out"
                href={~p"/logout"}
                method="delete"
                title="Sign out"
                class="flex items-center gap-1.5 rounded px-1.5 py-1 text-stone-500 transition-colors hover:bg-stone-50 hover:text-stone-900"
              >
                <.icon name="hero-arrow-right-start-on-rectangle" class="size-4 shrink-0" />
                <span class="sr-only md:not-sr-only">Sign out</span>
              </.link>
            <% end %>
            <a
              id="github-link"
              href={source_url()}
              target="_blank"
              rel="noopener"
              title="GlamScribe on GitHub"
              aria-label="GlamScribe on GitHub"
              class="rounded p-1 text-stone-400 transition-colors hover:bg-stone-50 hover:text-stone-900"
            >
              <%!-- GitHub's mark (Heroicons has no brand icons) --%>
              <svg viewBox="0 0 16 16" class="size-4" fill="currentColor" aria-hidden="true">
                <path d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.013 8.013 0 0016 8c0-4.42-3.58-8-8-8z" />
              </svg>
            </a>
          </div>
        </div>
      </header>

      <main class={["w-full flex-1", !@full_bleed && "mx-auto max-w-7xl px-4 py-6"]}>
        {render_slot(@inner_block)}
      </main>

      <.site_footer :if={@footer} />
    </div>

    <.flash_group flash={@flash} />
    """
  end

  defp admin?(scope), do: GlamScribe.Accounts.Scope.admin?(scope)

  defp site_footer(assigns) do
    ~H"""
    <footer id="site-footer" class="mt-12 border-t border-stone-200 bg-stone-100/60">
      <div class="mx-auto flex max-w-7xl flex-col gap-4 px-4 py-6 text-sm sm:flex-row sm:items-center sm:justify-between">
        <p class="max-w-md text-xs leading-relaxed text-stone-500">
          <span class="font-semibold text-stone-700">GlamScribe</span>
          turns scanned pages from libraries, archives and museums into text anyone can search,
          read by volunteers' browsers.
        </p>
        <nav aria-label="More" class="flex flex-wrap gap-x-5 gap-y-2 text-stone-600">
          <.footer_link id="footer-request" navigate={~p"/request"}>
            Request a collection
          </.footer_link>
          <.footer_link id="footer-highlights" navigate={~p"/highlights"}>
            Highlights
          </.footer_link>
          <.footer_link id="footer-institutions" navigate={~p"/institutions"}>
            Institutions
          </.footer_link>
          <.footer_link id="footer-data" href={~p"/data"}>Data and APIs</.footer_link>
          <.footer_link id="footer-evals" navigate={~p"/evals"}>Accuracy</.footer_link>
          <.footer_link id="footer-models" navigate={~p"/models"}>Models</.footer_link>
          <.footer_link id="footer-source" href={source_url()}>Source code</.footer_link>
        </nav>
      </div>
    </footer>
    """
  end

  attr :id, :string, required: true
  attr :navigate, :string, default: nil
  attr :href, :string, default: nil
  slot :inner_block, required: true

  defp footer_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@navigate}
      href={@href}
      class="underline decoration-stone-300 underline-offset-4 transition-colors hover:text-stone-900 hover:decoration-amber-500"
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  attr :navigate, :string, required: true
  attr :id, :string, default: nil
  attr :title, :string, default: nil
  attr :active, :boolean, default: false
  attr :icon, :string, required: true
  slot :inner_block, required: true

  defp nav_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@navigate}
      title={@title}
      class={[
        "flex items-center gap-1.5 rounded px-2 py-1 transition-colors",
        if(@active,
          do: "bg-stone-100 text-stone-900",
          else: "text-stone-500 hover:bg-stone-50 hover:text-stone-900"
        )
      ]}
    >
      <.icon name={@icon} class="size-4 shrink-0" />
      <%!-- icon-only on phones; the label stays for screen readers --%>
      <span class="sr-only md:not-sr-only">{render_slot(@inner_block)}</span>
    </.link>
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title="You're offline"
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Reconnecting… <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title="Something went wrong on our side"
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Reconnecting… <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @source_url "https://github.com/tpendragon/glamscribe"
  @doc "The source repository, linked from the header."
  def source_url, do: @source_url

  # dev builds sign admins in locally (GlamScribeWeb.DevAuthController)
  @dev_admin_login Application.compile_env(:glam_scribe, :dev_admin_login, false)

  @doc """
  Where admins sign in. The site links to it nowhere (volunteers don't sign
  in): admins go to `/auth/google` (`/dev/sign-in` in dev) directly.
  """
  def sign_in_path(dev_login? \\ @dev_admin_login)
  def sign_in_path(true), do: "/dev/sign-in"
  def sign_in_path(false), do: ~p"/auth/google"
end
