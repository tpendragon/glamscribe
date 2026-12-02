defmodule GlamScribeWeb.UserAuth do
  @moduledoc """
  Admin sessions (Google sign-in, see `GlamScribeWeb.AuthController`) and
  the `current_scope` every request and LiveView carries.

    * plug `:fetch_current_scope` — assigns `current_scope`
      (`GlamScribe.Accounts.Scope`) from the session;
    * plug `:require_admin` — controllers/routes for admins only;
    * `on_mount` `:mount_current_scope` and `:require_admin` — the same
      for LiveViews.

  LiveView events that change things must still check `admin?/1` in
  `handle_event`: events can be sent by hand to any mounted LiveView.
  """
  use GlamScribeWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller

  alias GlamScribe.Accounts
  alias GlamScribe.Accounts.Scope

  @session_key "admin_email"
  @not_admin "Only admins can do that."

  # --- plugs ----------------------------------------------------------------

  @doc "Assign `current_scope` from the session (anonymous when signed out)."
  def fetch_current_scope(conn, _opts) do
    assign(conn, :current_scope, Accounts.scope_for(get_session(conn, @session_key)))
  end

  @doc "Halt with a redirect home unless the caller is an admin."
  def require_admin(conn, _opts) do
    if admin?(conn) do
      conn
    else
      conn
      |> put_flash(:error, @not_admin)
      |> redirect(to: ~p"/")
      |> halt()
    end
  end

  @doc """
  Sign an admin in: a fresh session (new id, nothing carried over) holding
  their email, and a `live_socket_id` so signing out disconnects their
  LiveViews.
  """
  def log_in_admin(conn, email) do
    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_session(@session_key, email)
    |> put_session(
      :live_socket_id,
      "admin_sessions:#{Base.url_encode64(:crypto.strong_rand_bytes(16))}"
    )
  end

  @doc "Sign out: disconnect this session's LiveViews and clear the session."
  def log_out(conn) do
    if live_socket_id = get_session(conn, :live_socket_id) do
      GlamScribeWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  # --- LiveView ---------------------------------------------------------------

  @doc """
  `on_mount` hooks: `:mount_current_scope` assigns `current_scope`;
  `:require_admin` also halts (redirecting home) for non-admins.
  """
  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont, mount_current_scope(socket, session)}
  end

  def on_mount(:require_admin, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if admin?(socket) do
      {:cont, socket}
    else
      {:halt,
       socket
       |> Phoenix.LiveView.put_flash(:error, @not_admin)
       |> Phoenix.LiveView.redirect(to: ~p"/")}
    end
  end

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      Accounts.scope_for(session[@session_key])
    end)
  end

  # --- checks -------------------------------------------------------------------

  @doc "Whether a conn, socket or assigns map belongs to an admin."
  def admin?(%{assigns: assigns}), do: admin?(assigns)
  def admin?(%{} = assigns), do: Scope.admin?(assigns[:current_scope])

  @doc "The reply to an admin-only LiveView event sent by someone else."
  def refuse(socket), do: {:noreply, Phoenix.LiveView.put_flash(socket, :error, @not_admin)}
end
