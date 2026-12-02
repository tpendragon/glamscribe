defmodule GlamScribeWeb.AuthControllerTest do
  # one test changes the Google client config
  use GlamScribeWeb.ConnCase, async: false

  alias GlamScribeWeb.AuthController

  # what Ueberauth assigns after Google's callback
  defp google_auth(email, verified) do
    %Ueberauth.Auth{
      provider: :google,
      uid: "google-uid",
      info: %Ueberauth.Auth.Info{email: email},
      extra: %Ueberauth.Auth.Extra{
        raw_info: %{user: %{"email" => email, "email_verified" => verified}}
      }
    }
  end

  # run the callback action as if `plug Ueberauth` had just assigned `assigns`
  defp callback(conn, assigns) do
    conn
    |> init_test_session(%{"stale" => "value"})
    |> fetch_flash()
    |> Map.update!(:assigns, &Map.merge(&1, assigns))
    |> AuthController.callback(%{"provider" => "google"})
  end

  describe "GET /auth/google" do
    test "sends the browser to Google with our client id", %{conn: conn} do
      conn = get(conn, ~p"/auth/google")
      assert redirected_to(conn, 302) =~ "https://accounts.google.com/o/oauth2/v2/auth"
      assert redirected_to(conn, 302) =~ "client_id=test-client-id"
      assert redirected_to(conn, 302) =~ "scope=email"
    end

    test "says so when Google sign-in isn't configured", %{conn: conn} do
      config = Application.get_env(:ueberauth, Ueberauth.Strategy.Google.OAuth)
      Application.put_env(:ueberauth, Ueberauth.Strategy.Google.OAuth, client_id: nil)

      on_exit(fn ->
        Application.put_env(:ueberauth, Ueberauth.Strategy.Google.OAuth, config)
      end)

      conn = get(conn, ~p"/auth/google")
      assert redirected_to(conn) == ~p"/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "isn't configured"
    end

    test "unknown providers are turned away", %{conn: conn} do
      conn = get(conn, ~p"/auth/github")
      assert redirected_to(conn) == ~p"/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Unknown sign-in provider"

      conn = get(build_conn(), ~p"/auth/github/callback")
      assert redirected_to(conn) == ~p"/"
    end
  end

  describe "GET /auth/google/callback" do
    test "a verified admin email signs in with a fresh session", %{conn: conn} do
      conn = callback(conn, %{ueberauth_auth: google_auth("Admin@Example.com", true)})

      assert redirected_to(conn) == ~p"/admin"
      assert get_session(conn, "admin_email") == "admin@example.com"
      assert "admin_sessions:" <> _ = get_session(conn, :live_socket_id)
      # nothing carried over, and a new session id
      assert get_session(conn, "stale") == nil
      assert conn.private[:plug_session_info] == :renew
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Signed in as admin@example.com"
    end

    test "an unverified email is refused, even an admin's", %{conn: conn} do
      conn = callback(conn, %{ueberauth_auth: google_auth("admin@example.com", false)})

      assert redirected_to(conn) == ~p"/"
      assert get_session(conn, "admin_email") == nil
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "hasn't verified"
    end

    test "a missing email_verified is refused", %{conn: conn} do
      auth = %{google_auth("admin@example.com", true) | extra: %Ueberauth.Auth.Extra{}}
      conn = callback(conn, %{ueberauth_auth: auth})
      assert get_session(conn, "admin_email") == nil
    end

    test "a verified non-admin gets a polite flash and no session", %{conn: conn} do
      conn = callback(conn, %{ueberauth_auth: google_auth("visitor@example.com", true)})

      assert redirected_to(conn) == ~p"/"
      assert get_session(conn, "admin_email") == nil
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "isn't an admin"

      # and so isn't an admin anywhere
      conn = get(recycle(conn), ~p"/admin")
      assert redirected_to(conn) == ~p"/"
    end

    test "a failed Google round trip is reported", %{conn: conn} do
      conn = callback(conn, %{ueberauth_failure: %Ueberauth.Failure{provider: :google}})
      assert redirected_to(conn) == ~p"/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "didn't complete"
      assert get_session(conn, "admin_email") == nil
    end

    test "through the router, a callback without Google's state fails safely", %{conn: conn} do
      conn = get(conn, ~p"/auth/google/callback?code=forged")
      assert redirected_to(conn) == ~p"/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "didn't complete"
      assert get_session(conn, "admin_email") == nil
    end
  end

  describe "DELETE /logout" do
    test "clears the session and disconnects the admin's LiveViews", %{conn: conn} do
      GlamScribeWeb.Endpoint.subscribe("admin_sessions:test")

      conn =
        conn
        |> init_test_session(%{
          "admin_email" => "admin@example.com",
          "live_socket_id" => "admin_sessions:test"
        })
        |> delete(~p"/logout")

      assert redirected_to(conn) == ~p"/"
      assert get_session(conn, "admin_email") == nil
      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}

      conn = get(recycle(conn), ~p"/admin")
      assert redirected_to(conn) == ~p"/"
    end

    test "works when nobody is signed in", %{conn: conn} do
      conn = delete(conn, ~p"/logout")
      assert redirected_to(conn) == ~p"/"
    end
  end
end
