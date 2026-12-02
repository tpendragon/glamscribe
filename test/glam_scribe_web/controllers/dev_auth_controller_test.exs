defmodule GlamScribeWeb.DevAuthControllerTest do
  # toggles :dev_admin_login and :admin_emails app env
  use GlamScribeWeb.ConnCase, async: false

  alias GlamScribeWeb.{DevAuthController, Layouts}

  # the route only exists in dev builds, so call the action directly
  defp sign_in(conn, params \\ %{}) do
    conn
    |> Map.put(:method, "GET")
    |> Map.put(:request_path, "/dev/sign-in")
    |> Map.put(:params, params)
    |> init_test_session(%{})
    |> fetch_flash()
    |> DevAuthController.call(DevAuthController.init(:sign_in))
  end

  defp with_env(key, value) do
    old = Application.fetch_env(:glam_scribe, key)
    Application.put_env(:glam_scribe, key, value)

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:glam_scribe, key, v)
        :error -> Application.delete_env(:glam_scribe, key)
      end
    end)
  end

  describe "with dev sign-in enabled" do
    setup do
      with_env(:dev_admin_login, true)
      :ok
    end

    test "signs in as the first admin email and goes to /admin", %{conn: conn} do
      conn = sign_in(conn)

      assert redirected_to(conn) == ~p"/admin"
      assert get_session(conn, "admin_email") == "admin@example.com"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "local dev sign-in"

      # and the admin pages accept that session
      conn =
        build_conn() |> init_test_session(%{"admin_email" => get_session(conn, "admin_email")})

      assert html_response(get(conn, ~p"/admin"), 200) =~ "admin@example.com"
    end

    test "ignores any email in the request", %{conn: conn} do
      conn = sign_in(conn, %{"email" => "intruder@example.com"})
      assert get_session(conn, "admin_email") == "admin@example.com"
    end

    test "with no admin emails configured, nobody is signed in", %{conn: conn} do
      with_env(:admin_emails, [])
      conn = sign_in(conn)

      assert redirected_to(conn) == ~p"/"
      assert get_session(conn, "admin_email") == nil
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "ADMIN_EMAILS"
    end
  end

  test "refuses unless :dev_admin_login is on (second lock)", %{conn: conn} do
    with_env(:dev_admin_login, false)
    conn = sign_in(conn)

    assert conn.status == 404
    assert get_session(conn, "admin_email") == nil
  end

  test "the route isn't compiled into non-dev builds" do
    refute Application.get_env(:glam_scribe, :dev_admin_login)

    assert Phoenix.Router.route_info(GlamScribeWeb.Router, "GET", "/dev/sign-in", "localhost") ==
             :error
  end

  test "neither prod config nor runtime config can switch it on" do
    for env <- [:prod, :test] do
      config = Config.Reader.read!("config/config.exs", env: env)
      refute config[:glam_scribe][:dev_admin_login], "config.exs (#{env}) enables it"
    end

    refute File.read!("config/runtime.exs") =~ "dev_admin_login"
    assert Config.Reader.read!("config/config.exs", env: :dev)[:glam_scribe][:dev_admin_login]
  end

  test "the header's sign-in link follows the build" do
    assert Layouts.sign_in_path(true) == "/dev/sign-in"
    assert Layouts.sign_in_path(false) == "/auth/google"
    assert Layouts.sign_in_title(true) =~ "dev only"
    assert Layouts.sign_in_title(false) =~ "Google"
    # this (test) build links to Google
    assert Layouts.sign_in_path() == "/auth/google"
  end
end
