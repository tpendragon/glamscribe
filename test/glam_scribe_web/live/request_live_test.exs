defmodule GlamScribeWeb.RequestLiveTest do
  use GlamScribeWeb.ConnCase, async: true
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import Phoenix.LiveViewTest

  alias GlamScribe.{Institutions, ManifestRequests, Repo}
  alias GlamScribe.Library.{Item, ManifestRequest}

  @yale "https://collections.library.yale.edu/manifests/2002826"

  # each test its own client address: the per-address limit is global
  setup %{conn: conn} do
    n = System.unique_integer([:positive])
    ip = {10, rem(div(n, 65_536), 256), rem(div(n, 256), 256), rem(n, 256)}
    %{conn: %{conn | remote_ip: ip}, ip: ip |> :inet.ntoa() |> to_string()}
  end

  test "the form has labelled fields with hints tied to them", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/request")
    assert has_element?(view, "h1#request-heading")
    assert has_element?(view, "#request-form label[for='request_url']")
    assert has_element?(view, "#request_url[type='url'][aria-describedby='request_url-hint']")
    assert has_element?(view, "#request_url-hint", "https://")
    assert has_element?(view, "textarea#request_note[aria-describedby='request_note-hint']")
    assert has_element?(view, "#request_email-hint", "never shown publicly")
  end

  test "errors are shown next to the field and announced with it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/request")

    view |> form("#request-form", request: %{url: "https://localhost/m"}) |> render_change()

    view
    |> form("#request-form", request: %{url: "https://localhost/m", note: "x"})
    |> render_submit()

    assert has_element?(view, "#request_url[aria-invalid='true']")

    assert has_element?(
             view,
             "#request_url[aria-describedby='request_url-hint request_url-error']"
           )

    assert has_element?(view, "#request_url-error", "public website")
    assert Repo.aggregate(ManifestRequest, :count) == 0

    view
    |> form("#request-form", request: %{url: @yale, note: String.duplicate("n", 1001)})
    |> render_submit()

    assert has_element?(view, "#request_note[aria-invalid='true']")
    assert has_element?(view, "#request_note-error")
  end

  test "a request for a new library waits for a check; nothing is fetched", %{conn: conn} do
    test = self()

    GlamScribe.HTTPStub.stub(fn conn ->
      send(test, :fetched)
      Plug.Conn.send_resp(conn, 599, "")
    end)

    {:ok, view, _} = live(conn, ~p"/request")

    {:ok, status, _} =
      view
      |> form("#request-form", request: %{url: @yale, email: "me@example.org", note: "private"})
      |> render_submit()
      |> follow_redirect(conn)

    req = Repo.one!(ManifestRequest)
    assert has_element?(status, "#request-status[data-status='pending']")
    assert has_element?(status, "#request-status-heading", "Waiting for a check")
    assert has_element?(status, "#request-institution", "yale.edu")
    assert has_element?(status, "#request-url", @yale)
    assert has_element?(status, "#flash-info", "received your request")
    # email and note are never shown on the public page
    refute render(status) =~ "me@example.org"
    refute render(status) =~ "private"
    assert req.email == "me@example.org"
    refute_received :fetched
  end

  test "the status page follows the request", %{conn: conn, ip: ip} do
    {:ok, req} =
      ManifestRequests.create(%{"url" => "https://figgy.princeton.edu/concern/x/manifest"},
        ip: ip
      )

    {:ok, view, _} = live(conn, ~p"/request/#{req.public_id}")
    assert has_element?(view, "#request-status-heading", "Adding it to the queue")

    Repo.insert!(%Item{id: "it", label: "A Diary", manifest_url: "https://figgy.princeton.edu/x"})
    Repo.update_all(ManifestRequest, set: [status: "queued", item_id: "it"])
    {:ok, view, _} = live(conn, ~p"/request/#{req.public_id}")
    assert has_element?(view, "#request-status[data-status='queued']")
    assert has_element?(view, "#request-item-link[href='/items/it']", "A Diary")

    Repo.update_all(ManifestRequest,
      set: [status: "failed", item_id: nil, error: "The website took too long to answer."]
    )

    {:ok, view, _} = live(conn, ~p"/request/#{req.public_id}")
    assert has_element?(view, "#request-error", "too long")

    Repo.update_all(ManifestRequest, set: [status: "rejected"])
    {:ok, view, _} = live(conn, ~p"/request/#{req.public_id}")
    assert has_element?(view, "#request-status-heading", "can't add this one")
    assert has_element?(view, "#request-another[href='/request']")
  end

  test "an unknown request is a 404", %{conn: conn} do
    assert_raise Ecto.NoResultsError, fn -> live(conn, ~p"/request/nope") end
  end

  test "too many requests from one address are refused politely", %{conn: conn, ip: ip} do
    for n <- 1..ManifestRequests.per_ip_per_hour(),
        do: {:ok, _} = ManifestRequests.create(%{"url" => "#{@yale}/#{n}"}, ip: ip)

    {:ok, view, _} = live(conn, ~p"/request")
    view |> form("#request-form", request: %{url: "#{@yale}/more"}) |> render_submit()
    assert has_element?(view, "#flash-error", "try again in")
    refute Repo.get_by(ManifestRequest, url: "#{@yale}/more")
  end

  test "rejected libraries are refused at the form", %{conn: conn} do
    {:ok, _} = Institutions.reject(Institutions.ensure_requested("yale.edu"), "admin")
    {:ok, view, _} = live(conn, ~p"/request")
    view |> form("#request-form", request: %{url: @yale}) |> render_submit()
    assert has_element?(view, "#request_url-error", "aren't accepting")
  end
end
