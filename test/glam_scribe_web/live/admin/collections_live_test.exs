defmodule GlamScribeWeb.Admin.CollectionsLiveTest do
  use GlamScribeWeb.ConnCase, async: true
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import Phoenix.LiveViewTest

  alias GlamScribe.Collections
  alias GlamScribe.DigitalCollectionsStub, as: Stub
  alias GlamScribe.Library.Collection
  alias GlamScribe.Workers.IngestCollection

  @url "https://digital-collections.princeton.edu/collections/ethiopic_manuscripts"

  # admin-only page: every test runs signed in, except the gate tests below
  @moduletag :admin

  setup do
    Stub.install()
    :ok
  end

  defp preview(view, input) do
    view |> form("#collection-form", collection: %{input: input}) |> render_submit()
    render_async(view, 2_000)
  end

  test "renders the form and an empty list", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/collections")

    assert has_element?(view, "#collection-form #collection-input")
    assert has_element?(view, "#preview-collection")
    assert has_element?(view, "#queue-collection")
    assert has_element?(view, "#collections-empty")
    refute has_element?(view, "#collection-preview")
  end

  test "preview shows the title and item count", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/collections")
    preview(view, @url)

    assert has_element?(view, "#preview-title", "Ethiopic Manuscripts & Scrolls")
    assert has_element?(view, "#preview-count", "5")
    assert Collections.count() == 0

    # editing the input drops a preview that no longer matches
    view |> form("#collection-form", collection: %{input: @url}) |> render_change()
    assert has_element?(view, "#collection-preview")
    view |> form("#collection-form", collection: %{input: "other"}) |> render_change()
    refute has_element?(view, "#collection-preview")
  end

  test "an unknown collection fails the preview", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/collections")
    preview(view, "no-such-collection")

    assert has_element?(view, "#flash-error", "collection not found")
    refute has_element?(view, "#collection-preview")
  end

  test "invalid input is rejected without a request", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/collections")

    view
    |> form("#collection-form", collection: %{input: "https://example.org/collections/x"})
    |> render_submit()

    assert has_element?(view, "#collection-form", "only digital-collections")

    view |> form("#collection-form", collection: %{input: ""}) |> render_change()
    view |> element("#queue-collection") |> render_click()
    assert has_element?(view, "#collection-form", "enter a collection URL")
    refute_received {:stub_request, _, _, _}
  end

  test "queue after preview lists the collection and enqueues its job", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/collections")
    preview(view, @url)
    # the preview is reused: queueing makes no further requests
    assert flush() != []

    view |> element("#queue-collection") |> render_click()
    render_async(view, 2_000)

    refute_received {:stub_request, _, _, _}
    [c] = Collections.list()
    assert has_element?(view, "#flash-info", "Queued")
    assert has_element?(view, "#collections-#{c.id}", "Ethiopic Manuscripts & Scrolls")
    assert has_element?(view, "#collections-#{c.id}", "queued")
    assert has_element?(view, "#collection-count", "1 collections")
    refute has_element?(view, "#collection-preview")
    assert_enqueued(worker: IngestCollection, args: %{collection_id: c.id})
  end

  test "queue without a preview resolves first", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/collections")

    view
    |> form("#collection-form", collection: %{input: "ethiopic_manuscripts"})
    |> render_change()

    view |> element("#queue-collection") |> render_click()
    render_async(view, 2_000)

    assert [%Collection{slug: "ethiopic_manuscripts"}] = Collections.list()
    assert has_element?(view, "#flash-info", "Queued")
  end

  test "queueing an unknown collection shows an error", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/collections")
    view |> form("#collection-form", collection: %{input: "nope"}) |> render_change()
    view |> element("#queue-collection") |> render_click()
    render_async(view, 2_000)

    assert has_element?(view, "#flash-error", "Queueing failed")
    assert Collections.count() == 0
  end

  test "progress updates arrive over PubSub", %{conn: conn} do
    {:ok, c} = Collections.queue("ethiopic_manuscripts")
    {:ok, view, _html} = live(conn, ~p"/admin/collections")
    assert has_element?(view, "#collections-#{c.id}", "0/5")

    c =
      c
      |> Collection.changeset(%{status: "running", ingested_count: 2, skipped_count: 1})
      |> GlamScribe.Repo.update!()

    Collections.broadcast(c)
    assert has_element?(view, "#collections-#{c.id}", "3/5")
    assert has_element?(view, "#collections-#{c.id}", "running")

    Collections.broadcast(%{
      c
      | status: "error",
        error: "search page 2: HTTP 500",
        failed_count: 1
    })

    assert has_element?(view, "#collections-#{c.id}", "search page 2: HTTP 500")
  end

  test "a crashing request shows an error", %{conn: conn} do
    GlamScribe.HTTPStub.stub(fn _conn -> raise "boom" end)
    {:ok, view, _html} = live(conn, ~p"/admin/collections")

    ExUnit.CaptureLog.capture_log(fn -> preview(view, @url) end)
    assert has_element?(view, "#flash-error")
    refute has_element?(view, "#preview-collection[disabled]")
  end

  defp flush(acc \\ []) do
    receive do
      {:stub_request, _, _, _} = m -> flush([m | acc])
    after
      0 -> acc
    end
  end

  describe "for non-admins" do
    @describetag admin: false

    test "anonymous visitors are sent away", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/", flash: %{"error" => _}}}} =
               live(conn, ~p"/admin/collections")
    end

    test "a signed-in email that isn't on the admin list is sent away", %{conn: conn} do
      conn = log_in_admin(conn, "someone@example.com")

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/admin/collections")
    end
  end
end
