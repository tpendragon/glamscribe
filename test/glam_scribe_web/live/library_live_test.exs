defmodule GlamScribeWeb.LibraryLiveTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GlamScribe.Library
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Repo

  @item_id "11111111-2222-3333-4444-555555555555"

  defp seed_item(_) do
    item =
      Repo.insert!(%Item{
        id: @item_id,
        label: "Test Book",
        manifest_url: "https://example.org/manifest",
        pipeline: "glm",
        status: "processing",
        page_count: 2
      })

    for {status, i} <- Enum.with_index(["done", "queued"]) do
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: i,
        label: "p#{i + 1}",
        image_service: "https://iiif.example.org/iiif/2/img#{i}",
        width: 1000,
        height: 1500,
        status: status,
        text: if(status == "done", do: "Hello page", else: nil),
        regions:
          if(status == "done",
            do: [
              %{
                "bbox" => [10, 10, 900, 200],
                "label" => "title",
                "order" => 0,
                "text" => "Hello",
                "model" => "glm-ocr",
                "tier" => 1,
                "flags" => []
              },
              %{
                "bbox" => [10, 220, 900, 1200],
                "label" => "text",
                "order" => 1,
                "text" => "page",
                "model" => "glm-ocr",
                "tier" => 1,
                "flags" => ["repetition"]
              }
            ],
            else: []
          )
      })
    end

    %{item: item}
  end

  describe "library index" do
    setup :seed_item

    test "lists items with progress", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      # ingesting moved to /admin
      refute has_element?(view, "#ingest-form")
      assert has_element?(view, "#items-#{@item_id}", "Test Book")
      assert has_element?(view, "#items-#{@item_id}", "1 of 2 pages")
      assert has_element?(view, "#items-#{@item_id} [role=progressbar][aria-valuenow='1']")
    end

    test "updates live when an item changes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      Repo.update_all(Item, set: [label: "Renamed Book"])
      Library.broadcast(@item_id, {:item_updated, @item_id})
      assert has_element?(view, "#items-#{@item_id}", "Renamed Book")
    end

    test "a deleted item leaves the list", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#items-#{@item_id}")
      {:ok, _} = Library.delete_item(@item_id)
      refute has_element?(view, "#items-#{@item_id}")
    end

    test "the public doesn't see non-browser pipeline names", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#items-#{@item_id}", "glm")
    end

    test "only admins get the add-items links", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#library-admin-actions")

      {:ok, view, _html} = live(log_in_admin(conn), ~p"/")
      assert has_element?(view, "#library-add-items[href='/admin']")
      assert has_element?(view, "#library-add-collection[href='/admin/collections']")
    end
  end

  describe "item viewer" do
    setup :seed_item

    test "shows the page image, region overlay and text blocks", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}")
      assert has_element?(view, "#page-image svg rect.region-box[data-region='1']")
      assert has_element?(view, "#block-0", "Hello")
      # quality flags are a diagnostic for admins
      refute has_element?(view, "#block-1", "repetition")
      assert has_element?(view, "#next-page")

      {:ok, view, _html} = live(log_in_admin(conn), ~p"/items/#{@item_id}")
      assert has_element?(view, "#block-1", "repetition")
    end

    test "shows why the router picked the page's model, and table vs TOC", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}")
      refute has_element?(view, "#page-route")

      Repo.update_all(Page,
        set: [
          route: %{
            "pipeline" => "ovis",
            "reason" => "Chinese table of contents",
            "table_kind" => "toc"
          }
        ]
      )

      # routing is shown to admins only
      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}")
      refute has_element?(view, "#page-route")
      refute has_element?(view, "#page-table-kind")

      {:ok, view, _html} = live(log_in_admin(conn), ~p"/items/#{@item_id}")
      assert has_element?(view, "#page-route", "Chinese table of contents")
      assert has_element?(view, "#page-table-kind", "table of contents")
    end

    test "navigates pages with ?page and the nav event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}")
      render_hook(view, "nav", %{"dir" => 1})
      assert_patch(view, ~p"/items/#{@item_id}?page=2")
      assert has_element?(view, "#prev-page")
      refute has_element?(view, "#next-page")
    end

    test "live-updates the current page when it finishes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}?page=2")
      page = Library.get_page!(@item_id, 1)

      page
      |> Page.changeset(%{
        status: "done",
        regions: [
          %{"bbox" => [0, 0, 10, 10], "label" => "text", "order" => 0, "text" => "Fresh text"}
        ]
      })
      |> Repo.update!()

      Library.broadcast(@item_id, {:page_updated, @item_id, page.id})
      assert has_element?(view, "#block-0", "Fresh text")
    end

    test "a whole-page reading shows the page text, and not the layout boxes it didn't use", %{
      conn: conn
    } do
      Library.get_page!(@item_id, 0)
      |> Page.changeset(%{
        text: "Read by a browser",
        regions: [
          %{
            "bbox" => [0, 0, 1000, 1500],
            "label" => "page",
            "order" => -1,
            "text" => nil,
            "model" => "browser-lighton3-1b",
            "tier" => 1
          },
          %{
            "bbox" => [10, 10, 900, 200],
            "label" => "text",
            "order" => 0,
            "text" => nil,
            "model" => "browser-lighton3-1b",
            "tier" => 1
          }
        ]
      })
      |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}")
      assert has_element?(view, "#whole-page-text", "Read by a browser")
      # readers get the model's name; admins its pipeline id
      assert has_element?(view, "#whole-page-text", "LightOnOCR-3 1B in the browser")
      refute has_element?(view, "#whole-page-text", "browser-lighton3-1b")
      refute has_element?(view, "#region-blocks")
      refute has_element?(view, "#page-image svg rect.region-box")

      {:ok, view, _html} = live(log_in_admin(conn), ~p"/items/#{@item_id}")
      assert has_element?(view, "#whole-page-text", "browser-lighton3-1b")
    end

    test "a whole-page reading with the model's own boxes shows those, not the layout's", %{
      conn: conn
    } do
      layout = %{"bbox" => [10, 10, 900, 200], "label" => "text", "order" => 0, "text" => nil}

      model =
        for {t, i} <- Enum.with_index(["Header", "Body"]) do
          %{
            "bbox" => [0, i * 100, 500, i * 100 + 90],
            "label" => "text",
            "order" => i,
            "text" => t,
            "model" => "browser-chandra2",
            "source" => "model"
          }
        end

      Library.get_page!(@item_id, 0)
      |> Page.changeset(%{text: "Header\n\nBody", regions: [layout | model]})
      |> Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}")
      refute has_element?(view, "#whole-page-text")
      assert has_element?(view, "#block-0", "Header")
      assert has_element?(view, "#block-1", "Body")
      refute has_element?(view, "#block-2")

      boxes =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#page-image svg rect.region-box")

      assert Enum.count(boxes) == 2
    end

    test "full text toggle and download", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/items/#{@item_id}")
      view |> element("#toggle-full-text") |> render_click()
      # full text is built from regions in reading order, one section per page
      assert has_element?(view, "#ft-page-0", "Hello")
      assert has_element?(view, "#ft-page-0", "page")
      assert has_element?(view, "#ft-page-1")

      conn = get(conn, ~p"/items/#{@item_id}/text.txt")
      assert response(conn, 200) =~ "Hello\n\npage"
      assert response_content_type(conn, :text) =~ "text/plain"
    end
  end
end
