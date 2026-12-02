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
    doc: ":library, :evals, :models, :contribute or :admin; highlights the nav"

  attr :full_bleed, :boolean, default: false, doc: "skip the max-width content wrapper"

  slot :inner_block, required: true
  slot :crumbs, doc: "breadcrumb trail shown next to the brand"

  def app(assigns) do
    ~H"""
    <header class="sticky top-0 z-30 border-b border-stone-200 bg-white/90 backdrop-blur">
      <div class="flex h-11 items-center gap-4 px-4">
        <.link navigate={~p"/"} class="flex items-center gap-2 font-semibold tracking-tight">
          <span class="grid size-6 place-items-center rounded bg-stone-900 text-[11px] font-bold text-amber-300">
            Aa
          </span>
          <span class="text-sm">GlamScribe</span>
        </.link>
        <nav class="flex items-center gap-1 text-sm">
          <.nav_link navigate={~p"/"} active={@section == :library} icon="hero-book-open">
            Library
          </.nav_link>
          <.nav_link navigate={~p"/evals"} active={@section == :evals} icon="hero-chart-bar">
            Evals
          </.nav_link>
          <.nav_link navigate={~p"/models"} active={@section == :models} icon="hero-cpu-chip">
            Models
          </.nav_link>
          <.nav_link
            navigate={~p"/contribute"}
            active={@section == :contribute}
            icon="hero-user-group"
          >
            Contribute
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
        </nav>
        <div :if={@crumbs != []} class="flex min-w-0 items-center gap-2 text-sm text-stone-500">
          <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-stone-300" />
          <div class="flex min-w-0 items-center gap-2 truncate">{render_slot(@crumbs)}</div>
        </div>
        <div id="session-links" class="ml-auto flex shrink-0 items-center gap-3 text-sm">
          <%= if admin?(@current_scope) do %>
            <span id="admin-email" class="hidden text-xs text-stone-500 sm:inline">
              {@current_scope.email}
            </span>
            <.link
              id="sign-out"
              href={~p"/logout"}
              method="delete"
              class="rounded px-2 py-1 text-stone-500 transition-colors hover:bg-stone-50 hover:text-stone-900"
            >
              Sign out
            </.link>
          <% else %>
            <.link
              id="sign-in"
              href={sign_in_path()}
              class="rounded px-2 py-1 text-stone-400 transition-colors hover:bg-stone-50 hover:text-stone-900"
              title={sign_in_title()}
            >
              Sign in
            </.link>
          <% end %>
        </div>
      </div>
    </header>

    <main class={[!@full_bleed && "mx-auto max-w-7xl px-4 py-6"]}>
      {render_slot(@inner_block)}
    </main>

    <.flash_group flash={@flash} />
    """
  end

  defp admin?(scope), do: GlamScribe.Accounts.Scope.admin?(scope)

  attr :navigate, :string, required: true
  attr :id, :string, default: nil
  attr :active, :boolean, default: false
  attr :icon, :string, required: true
  slot :inner_block, required: true

  defp nav_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@navigate}
      class={[
        "flex items-center gap-1.5 rounded px-2 py-1 transition-colors",
        if(@active,
          do: "bg-stone-100 text-stone-900",
          else: "text-stone-500 hover:bg-stone-50 hover:text-stone-900"
        )
      ]}
    >
      <.icon name={@icon} class="size-4" />
      {render_slot(@inner_block)}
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
        title="We can't find the internet"
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title="Something went wrong!"
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  # dev builds sign admins in locally (GlamScribeWeb.DevAuthController)
  @dev_admin_login Application.compile_env(:glam_scribe, :dev_admin_login, false)

  @doc false
  def sign_in_path(dev_login? \\ @dev_admin_login)
  def sign_in_path(true), do: "/dev/sign-in"
  def sign_in_path(false), do: ~p"/auth/google"

  @doc false
  def sign_in_title(dev_login? \\ @dev_admin_login)
  def sign_in_title(true), do: "Sign in as the local admin (dev only)"
  def sign_in_title(false), do: "Admins sign in with Google"
end
