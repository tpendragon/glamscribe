defmodule GlamScribeWeb.AuthController do
  @moduledoc """
  Admin sign-in with Google (Ueberauth). `GET /auth/google` sends the
  browser to Google; Google returns to `GET /auth/google/callback`, where
  only a verified email on the admin list (`GlamScribe.Accounts`) is let
  in. There are no other accounts: anyone else gets a polite flash.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.Accounts
  alias GlamScribeWeb.UserAuth

  plug :require_google_config when action == :request
  plug Ueberauth

  # Ueberauth redirects to Google before this runs; reached only when the
  # provider isn't one we know.
  def request(conn, _params) do
    conn |> put_flash(:error, "Unknown sign-in provider.") |> redirect(to: ~p"/")
  end

  def callback(%{assigns: %{ueberauth_failure: _failure}} = conn, _params) do
    conn
    |> put_flash(:error, "Google sign-in didn't complete. Please try again.")
    |> redirect(to: ~p"/")
  end

  def callback(%{assigns: %{ueberauth_auth: auth}} = conn, _params) do
    user = (auth.extra && auth.extra.raw_info && auth.extra.raw_info[:user]) || %{}

    case Accounts.admit(auth.info.email, user["email_verified"]) do
      {:ok, email} ->
        conn
        |> UserAuth.log_in_admin(email)
        |> put_flash(:info, "Signed in as #{email}.")
        |> redirect(to: ~p"/admin")

      {:error, :unverified} ->
        conn
        |> put_flash(
          :error,
          "Google hasn't verified that email address, so we can't sign you in."
        )
        |> redirect(to: ~p"/")

      {:error, :not_admin} ->
        conn
        |> put_flash(
          :error,
          "Thanks for stopping by! #{auth.info.email} isn't an admin here. " <>
            "You don't need an account to browse or to contribute from your browser."
        )
        |> redirect(to: ~p"/")
    end
  end

  # a provider we don't have (Ueberauth didn't run)
  def callback(conn, params), do: request(conn, params)

  def logout(conn, _params) do
    conn
    |> UserAuth.log_out()
    |> put_flash(:info, "Signed out.")
    |> redirect(to: ~p"/")
  end

  defp require_google_config(conn, _opts) do
    config = Application.get_env(:ueberauth, Ueberauth.Strategy.Google.OAuth, [])

    if config[:client_id] in [nil, ""] or config[:client_secret] in [nil, ""] do
      conn
      |> put_flash(:error, "Google sign-in isn't configured on this server.")
      |> redirect(to: ~p"/")
      |> halt()
    else
      conn
    end
  end
end
