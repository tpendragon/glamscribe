defmodule GlamScribeWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use GlamScribeWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint GlamScribeWeb.Endpoint

      use GlamScribeWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import GlamScribeWeb.ConnCase
    end
  end

  setup tags do
    GlamScribe.DataCase.setup_sandbox(tags)
    conn = Phoenix.ConnTest.build_conn()
    conn = if tags[:admin], do: log_in_admin(conn), else: conn
    {:ok, conn: conn}
  end

  @admin_email "admin@example.com"

  @doc "The test admin (on the admin list in config/test.exs)."
  def admin_email, do: @admin_email

  @doc """
  A conn whose session is signed in as `email` (what
  `GlamScribeWeb.UserAuth.log_in_admin/2` stores). Tag a test `@tag :admin`
  to start signed in as the test admin.
  """
  def log_in_admin(conn, email \\ @admin_email) do
    Phoenix.ConnTest.init_test_session(conn, %{"admin_email" => email})
  end
end
