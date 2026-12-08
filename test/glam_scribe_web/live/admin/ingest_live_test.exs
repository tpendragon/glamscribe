defmodule GlamScribeWeb.Admin.IngestLiveTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GlamScribe.{HTTPStub, Repo, Volunteer}
  alias GlamScribe.Library.Item

  describe "anonymous visitors" do
    test "are redirected home from /admin", %{conn: conn} do
      conn = get(conn, ~p"/admin")
      assert redirected_to(conn) == ~p"/"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Only admins"
    end

    test "can't mount the LiveView either", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/admin")
    end

    test "are refused by the module's own hook, outside any live_session", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/"}}} =
               live_isolated(conn, GlamScribeWeb.Admin.IngestLive)
    end

    test "see no sign-in link and no Admin link", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/")
      refute has_element?(view, "#sign-in")
      # the source repository, top right, for everyone
      assert has_element?(
               view,
               "#github-link[href='https://github.com/tpendragon/glamscribe']"
             )

      # Contribute comes right after Library
      hrefs =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("header nav a")
        |> LazyHTML.attribute("href")

      assert Enum.take(hrefs, 2) == ["/", "/contribute"]

      refute has_element?(view, "#sign-out")
      refute has_element?(view, "#nav-admin")
      refute has_element?(view, "#nav-jobs")
    end
  end

  describe "a session for an email that isn't (or is no longer) an admin" do
    test "is turned away", %{conn: conn} do
      conn = log_in_admin(conn, "visitor@example.com")
      assert redirected_to(get(conn, ~p"/admin")) == ~p"/"
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/admin")
    end
  end

  describe "admins" do
    @describetag :admin

    test "see the admin page, their email and Sign out", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/admin")
      assert has_element?(view, "#ingest-form")
      assert has_element?(view, "#cli-token-form")
      assert has_element?(view, "#admin-nav a[href='/oban']")
      assert has_element?(view, "#admin-nav a[href='/dev/dashboard']")
      assert has_element?(view, "#admin-email", admin_email())
      assert has_element?(view, "#sign-out[href='/logout'][data-method='delete']")
      assert has_element?(view, "#nav-admin")
      assert has_element?(view, "#nav-jobs[href='/oban']")
    end

    test "ingest rejects empty and unparseable input", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/admin")

      view |> form("#ingest-form", ingest: %{input: ""}) |> render_submit()
      assert has_element?(view, "#ingest-form", "Enter a IIIF manifest or collection URL.")

      view |> form("#ingest-form", ingest: %{input: "  "}) |> render_change()
      view |> form("#ingest-form", ingest: %{input: "not a manifest"}) |> render_submit()
      render_async(view, 2_000)
      assert has_element?(view, "#flash-error", "Ingest failed")
    end

    test "ingests a manifest with a chosen pipeline", %{conn: conn} do
      manifest = File.read!("test/support/fixtures/manifest_v3.json") |> Jason.decode!()
      HTTPStub.stub(fn conn -> Req.Test.json(conn, manifest) end)

      {:ok, view, _} = live(conn, ~p"/admin")
      # the ingest runs in the LiveView's async task
      Req.Test.allow(HTTPStub, self(), view.pid)

      view
      |> form("#ingest-form",
        ingest: %{input: "https://example.org/iiif/book1/manifest", pipeline: "browser-nemotron"}
      )
      |> render_submit()

      render_async(view, 2_000)
      assert has_element?(view, "#flash-info", "Added")
      assert [%Item{pipeline: "browser-nemotron"}] = Repo.all(Item)
    end

    test "a multi-volume work ingests every volume; failures say which", %{conn: conn} do
      volume = File.read!("test/support/fixtures/manifest_v2.json") |> Jason.decode!()

      serve = fn missing ->
        HTTPStub.stub(fn conn ->
          case conn.request_path do
            "/work/manifest" ->
              Req.Test.json(conn, %{
                "@type" => "sc:Collection",
                "label" => "The work",
                "manifests" => [
                  %{"@id" => "https://example.org/v1/manifest"},
                  %{"@id" => "https://example.org/v2/manifest"}
                ]
              })

            "/v2/manifest" when missing ->
              Plug.Conn.send_resp(conn, 404, "")

            "/notjson/manifest" ->
              Req.Test.json(conn, %{"hello" => "world"})

            path ->
              Req.Test.json(conn, Map.merge(volume, %{"@id" => path, "label" => "Vol. #{path}"}))
          end
        end)
      end

      {:ok, view, _} = live(conn, ~p"/admin")
      Req.Test.allow(HTTPStub, self(), view.pid)

      ingest = fn url ->
        view |> form("#ingest-form", ingest: %{input: url}) |> render_submit()
        render_async(view, 2_000)
      end

      serve.(true)
      ingest.("https://example.org/work/manifest")
      assert has_element?(view, "#flash-error", "item https://example.org/v2/manifest")

      serve.(false)
      ingest.("https://example.org/work/manifest")
      assert has_element?(view, "#flash-info", "Added 2 items")
      assert has_element?(view, "#flash-info", "The work — Vol. /v2/manifest")
      assert Repo.aggregate(Item, :count) == 2

      ingest.("https://example.org/notjson/manifest")
      assert has_element?(view, "#flash-error", "isn't a IIIF manifest")
    end

    test "an unknown pipeline sent by hand is refused", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/admin")

      render_submit(view, "ingest", %{
        "ingest" => %{"input" => "https://example.org/m", "pipeline" => "evil"}
      })

      assert has_element?(view, "#flash-error", "Unknown pipeline")
    end

    test "issue a command-line token: shown once, listed, revocable", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/admin")
      assert has_element?(view, "#cli-accounts-empty")

      view |> form("#cli-token-form", cli_token: %{name: "lab-mac"}) |> render_submit()
      assert has_element?(view, "#new-cli-token", "lab-mac")

      [account] = Volunteer.list_cli_accounts()
      assert account.admin_issued and account.issued_by == admin_email()
      assert has_element?(view, "#cli_accounts-#{account.id}", "lab-mac")

      token =
        view
        |> element("#new-cli-token-value")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()

      assert Volunteer.authenticate(token) == {:ok, %{name: "lab-mac", cli?: true}}

      view |> element("#dismiss-cli-token") |> render_click()
      refute has_element?(view, "#new-cli-token")

      view |> element("#revoke-#{account.id}") |> render_click()
      assert has_element?(view, "#flash-info", "Revoked")
      refute has_element?(view, "#cli_accounts-#{account.id}")
      assert Volunteer.authenticate(token) == :error
    end

    test "token names are validated; bad revokes are reported", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/admin")
      view |> form("#cli-token-form", cli_token: %{name: "x"}) |> render_submit()
      assert has_element?(view, "#cli-token-form", "Use 2 to 40 characters.")

      render_click(view, "revoke_token", %{"id" => "999999"})
      assert has_element?(view, "#flash-error", "No such token")
      render_click(view, "revoke_token", %{"id" => "nope"})
      assert has_element?(view, "#flash-error", "No such token")

      # browser tokens can't be revoked from here
      {:ok, browser, _} = Volunteer.register("tabby")
      render_click(view, "revoke_token", %{"id" => to_string(browser.id)})
      assert has_element?(view, "#flash-error", "No such token")
    end
  end
end
