defmodule GlamScribeWeb.InstitutionLiveTest do
  @moduledoc "/institutions, /institutions/:domain and its bulk download."
  # app env (the exports dir): not async
  use GlamScribeWeb.ConnCase, async: false
  use Oban.Testing, repo: GlamScribe.Repo

  import Phoenix.LiveViewTest

  alias GlamScribe.{Institutions, Repo}
  alias GlamScribe.Library.{Institution, Item, Page}
  alias GlamScribe.Workers.ExportCollection

  setup do
    dir = Path.join(System.tmp_dir!(), "glam_scribe_inst_#{System.unique_integer([:positive])}")
    GlamScribe.TestEnv.put_env(:collection_exports_dir, dir)
    on_exit(fn -> File.rm_rf(dir) end)

    inst =
      Repo.insert!(%Institution{
        domain: "example.edu",
        name: "Example Library",
        status: "approved"
      })

    item!(inst, "book", "A Book", 2)
    item!(inst, "map", "A Map", 1)
    item!(inst, "letters", "Letters", 0)
    %{inst: inst}
  end

  defp item!(inst, id, label, done) do
    url = "https://iiif.#{inst.domain}/#{id}/manifest"

    Repo.insert!(%Item{
      id: id,
      label: label,
      manifest_url: url,
      institution_id: inst.id,
      status: "processing",
      page_count: max(done, 1)
    })

    for n <- 0..(max(done, 1) - 1) do
      Repo.insert!(%Page{
        item_id: id,
        canvas_index: n,
        canvas_id: "#{url}/canvas #{n}",
        status: if(n < done, do: "done", else: "offered"),
        text: if(n < done, do: "#{label} page #{n}")
      })
    end
  end

  test "the index lists approved institutions with items", %{conn: conn, inst: inst} do
    Repo.insert!(%Institution{domain: "waiting.org", name: "Waiting", status: "pending"})
    {:ok, view, _} = live(conn, ~p"/institutions")

    assert has_element?(view, "#institution-#{inst.id}", "Example Library")
    assert has_element?(view, "#institution-#{inst.id}", "3 items · 3 pages finished")
    refute render(view) =~ "Waiting"
    assert has_element?(view, "#main-nav a[href='/institutions']")

    assert {:ok, _, html} =
             view
             |> element("#institution-#{inst.id} a")
             |> render_click()
             |> follow_redirect(conn)

    assert html =~ "institution-embed"
  end

  test "with none yet, the index says so", %{conn: conn} do
    Repo.delete_all(Page)
    Repo.delete_all(Item)
    {:ok, view, _} = live(conn, ~p"/institutions")
    assert has_element?(view, "#institutions-empty")
  end

  test "an institution's page: totals, downloads, items", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/institutions/example.edu")

    assert has_element?(view, "#institution-header", "Example Library")
    assert has_element?(view, "#institution-totals", "2 with text")
    assert has_element?(view, "#institution-totals", "75%")

    assert has_element?(
             view,
             "#download-institution-gz[href='/institutions/example.edu/pages.jsonl.gz']"
           )

    assert has_element?(
             view,
             "#download-institution-jsonl[href='/institutions/example.edu/pages.jsonl']"
           )

    assert has_element?(view, "#item-book a[href='/items/book/pages.jsonl']")
    assert has_element?(view, "#item-book a[href$='/iiif/items/book/manifest.json']")
    # the same downloads, named by format, as on the item page
    assert has_element?(view, "#item-book-download-text", "Text (.txt)")
    assert has_element?(view, "#item-book-download-alto", "ALTO XML")
    assert has_element?(view, "#item-book a[href='/items/book/alto.zip']")
    assert has_element?(view, "#item-book a[href='/items/book/hocr.zip']")
    # nothing read yet: no downloads
    refute has_element?(view, "#item-letters a[href='/items/letters/text.txt']")
    refute has_element?(view, "#items-pages")

    assert has_element?(
             view,
             "#harvest-feed",
             "/iiif/discovery/institutions/example.edu/collection.json"
           )
  end

  test "the references to add to its own manifests, filled in with its own canvas", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/institutions/example.edu")

    # (the canvas id has a space in it)
    canvas = "https%3A%2F%2Fiiif.example.edu%2Fbook%2Fmanifest%2Fcanvas%200"
    manifest = "https%3A%2F%2Fiiif.example.edu%2Fbook%2Fmanifest"

    assert has_element?(view, "#embed-example", "A Book")

    assert has_element?(
             view,
             "#embed-canvas",
             "/iiif/annotations?canvas=#{canvas}&manifest=#{manifest}"
           )

    assert has_element?(view, "#embed-canvas", "/iiif/transcription?manifest=#{manifest}")
    assert has_element?(view, "#embed-search", "/iiif/search/2/#{manifest}")
    assert has_element?(view, "#embed-search", "SearchService1")

    # another item as the example
    view |> element("#example-map") |> render_click()
    assert_patch(view, ~p"/institutions/example.edu?example=map")
    assert has_element?(view, "#embed-example", "A Map")
    assert has_element?(view, "#embed-search", "map%2Fmanifest")

    # one that isn't its: the default
    {:ok, view, _} = live(conn, ~p"/institutions/example.edu?example=nope")
    assert has_element?(view, "#embed-example", "A Book")
  end

  test "before anything is read, no references", %{conn: conn} do
    Repo.insert!(%Institution{domain: "new.org", name: "New", status: "approved"})
    |> then(&item!(&1, "fresh", "Fresh", 0))

    {:ok, view, _} = live(conn, ~p"/institutions/new.org")
    assert has_element?(view, "#embed-none")
    assert has_element?(view, "#institution-totals", "0%")
  end

  test "an item still being ingested has no pages yet", %{conn: conn} do
    inst = Repo.insert!(%Institution{domain: "slow.org", name: "Slow", status: "approved"})

    Repo.insert!(%Item{
      id: "ingesting",
      label: "Ingesting",
      manifest_url: "https://slow.org/m",
      institution_id: inst.id,
      status: "pending",
      page_count: 0
    })

    {:ok, view, _} = live(conn, ~p"/institutions/slow.org")
    assert has_element?(view, "#institution-totals", "0%")
  end

  test "search and paging", %{conn: conn, inst: inst} do
    for n <- 1..Institutions.per_page(), do: item!(inst, "more-#{n}", "More #{n}", 0)
    {:ok, view, _} = live(conn, ~p"/institutions/example.edu")

    view |> element("#items-next") |> render_click()
    assert_patch(view, ~p"/institutions/example.edu?page=2")
    assert has_element?(view, "#items-prev")
    refute has_element?(view, "#items-next")

    view |> element("#items-prev") |> render_click()
    assert_patch(view, ~p"/institutions/example.edu")

    view |> form("#items-search", items: %{q: "map"}) |> render_change()
    assert_patch(view, ~p"/institutions/example.edu?q=map")
    assert has_element?(view, "#item-map")
    refute has_element?(view, "#item-book")

    view |> form("#items-search", items: %{q: "nothing like it"}) |> render_submit()
    assert has_element?(view, "#items-empty")

    {:ok, view, _} = live(conn, ~p"/institutions/example.edu?page=x")
    assert has_element?(view, "#item-book")
  end

  test "an unknown or unapproved domain goes to the index", %{conn: conn} do
    Repo.insert!(%Institution{domain: "waiting.org", name: "Waiting", status: "pending"})

    for d <- ["nope.org", "waiting.org"] do
      assert {:error, {:live_redirect, %{to: "/institutions", flash: flash}}} =
               live(conn, ~p"/institutions/#{d}")

      assert flash["error"] =~ d
    end
  end

  test "an item's page links to its institution's", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/items/book")
    assert has_element?(view, "#item-institution[href='/institutions/example.edu']")
  end

  describe "the bulk download" do
    test "202 until it's generated, then the file", %{conn: conn, inst: inst} do
      conn1 = get(conn, ~p"/institutions/example.edu/pages.jsonl")
      assert json_response(conn1, 202)["status"] == "generating"
      assert_enqueued(worker: ExportCollection, args: %{institution_id: inst.id})

      assert :ok = perform_job(ExportCollection, %{institution_id: inst.id})

      conn2 = get(build_conn(), ~p"/institutions/example.edu/pages.jsonl")
      assert conn2.status == 200

      assert get_resp_header(conn2, "content-disposition") == [
               ~s(attachment; filename="example.edu.jsonl")
             ]

      assert get_resp_header(conn2, "access-control-allow-origin") == ["*"]

      conn3 = get(build_conn(), ~p"/institutions/example.edu/pages.jsonl.gz")
      assert conn3.status == 200
      assert get_resp_header(conn3, "content-type") == ["application/gzip"]
    end

    test "answers CORS preflights", %{conn: conn} do
      conn =
        conn
        |> put_req_header("origin", "https://library.example.org")
        |> put_req_header("access-control-request-method", "GET")
        |> options(~p"/institutions/example.edu/pages.jsonl")

      assert conn.status in [200, 204]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    end

    test "an unknown or unapproved domain is 404", %{conn: conn} do
      Repo.insert!(%Institution{domain: "waiting.org", name: "Waiting", status: "pending"})
      assert json_response(get(conn, ~p"/institutions/nope.org/pages.jsonl"), 404)
      assert json_response(get(build_conn(), ~p"/institutions/waiting.org/pages.jsonl.gz"), 404)
    end
  end
end
