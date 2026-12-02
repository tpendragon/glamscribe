defmodule GlamScribeWeb.GoldVisibilityTest do
  # M4: pages used as volunteer gold don't leak their answers, and items
  # that only hold gold pages don't exist for the public
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias GlamScribe.{Evals, Library, Repo, Volunteer}
  alias GlamScribe.Evals.{Result, Run}
  alias GlamScribe.Library.{Collection, CollectionItem, Item, Page}

  describe "gold eval pages" do
    setup do
      # a gold page with an open page in its category
      open_in = fn g ->
        Enum.find(Evals.pages(), &(&1.category == g.category and not Evals.gold?(&1)))
      end

      gold = Enum.find(Evals.gold_pages(), open_in)
      open = open_in.(gold)

      run =
        Repo.insert!(%Run{
          pipeline: "glm",
          status: "done",
          config: %{},
          summary: %{"overall" => %{"cer" => 0.1}}
        })

      for {p, cer} <- [{gold, 0.25}, {open, 0.05}] do
        Repo.insert!(%Result{
          eval_run_id: run.id,
          page_key: p.id,
          category: p.category,
          cer: cer,
          output: "OUTPUT-#{p.id}",
          regions: [],
          stats: %{"ref_chars" => 100, "hyp_chars" => 90}
        })
      end

      %{gold: gold, open: open, run: run}
    end

    test "the designated pages are flagged in the eval set, each with ground truth" do
      gold = Evals.gold_pages()
      assert length(gold) == 8
      assert Enum.all?(gold, &is_binary(&1.ground_truth))
      assert Evals.gold_ids() == MapSet.new(gold, & &1.id)
      refute Evals.gold?(%{id: "x"})
    end

    test "the public page says it's hidden and shows no answers", %{conn: conn, gold: gold} do
      {:ok, view, html} = live(conn, ~p"/evals/pages/#{gold.id}")
      assert has_element?(view, "#gold-hidden")
      refute has_element?(view, "#ground-truth")
      refute has_element?(view, "#run-output")
      refute has_element?(view, "#page-runs")
      refute has_element?(view, "#eval-page-image")
      refute html =~ "OUTPUT-"
      refute html =~ String.slice(gold.ground_truth, 0, 40)
    end

    @tag :admin
    test "admins see everything, marked as gold", %{conn: conn, gold: gold, run: run} do
      {:ok, view, _} = live(conn, ~p"/evals/pages/#{gold.id}?run=#{run.id}")
      refute has_element?(view, "#gold-hidden")
      assert has_element?(view, "#gold-badge")
      assert has_element?(view, "#ground-truth")
      assert has_element?(view, "#run-output", "OUTPUT-#{gold.id}")
    end

    test "a run's public table aggregates gold pages", %{
      conn: conn,
      gold: gold,
      open: open,
      run: run
    } do
      {:ok, view, html} = live(conn, ~p"/evals/runs/#{run.id}")
      assert has_element?(view, "#results-hidden", "1 page is hidden")
      assert has_element?(view, "#results-hidden", "25.0%")
      assert has_element?(view, "#results a[href='/evals/pages/#{open.id}?run=#{run.id}']")
      refute html =~ gold.id
    end

    @tag :admin
    test "admins get every row", %{conn: conn, gold: gold, run: run} do
      {:ok, view, _} = live(conn, ~p"/evals/runs/#{run.id}")
      refute has_element?(view, "#results-hidden")
      assert has_element?(view, "#results a[href='/evals/pages/#{gold.id}?run=#{run.id}']")
    end

    test "a run whose hidden results have no score still says so", %{conn: conn, gold: gold} do
      run = Repo.insert!(%Run{pipeline: "x", status: "done", config: %{}, summary: %{}})

      Repo.insert!(%Result{
        eval_run_id: run.id,
        page_key: gold.id,
        category: gold.category,
        output: "",
        regions: [],
        stats: %{}
      })

      {:ok, view, _} = live(conn, ~p"/evals/runs/#{run.id}")
      assert has_element?(view, "#results-hidden", "—")
    end

    test "the category page lists only open pages; the mean includes gold", %{
      conn: conn,
      gold: gold,
      open: open,
      run: run
    } do
      {:ok, view, html} = live(conn, ~p"/evals/categories/#{gold.category}")
      assert has_element?(view, "#category-hidden")
      assert has_element?(view, "#category-page-#{open.id}")
      refute has_element?(view, "#category-page-#{gold.id}")
      refute has_element?(view, "#category-cell-#{run.id}-#{gold.id}")
      assert has_element?(view, "#category-mean-#{run.id}", "0.150")
      refute html =~ gold.id
    end

    @tag :admin
    test "admins see gold pages on the category page, badged", %{conn: conn, gold: gold, run: run} do
      {:ok, view, _} = live(conn, ~p"/evals/categories/#{gold.category}")
      refute has_element?(view, "#category-hidden")
      assert has_element?(view, "#gold-#{gold.id}")
      assert has_element?(view, "#category-cell-#{run.id}-#{gold.id}")
    end

    test "the dashboard doesn't picture gold pages", %{conn: conn, gold: gold} do
      {:ok, _view, html} = live(conn, ~p"/evals")
      refute html =~ ~s(alt="#{gold.id}")
    end

    test "import_gold/0 uses only the designated pages" do
      assert Volunteer.import_gold() == 8

      imported =
        Repo.all(from p in Page, where: not is_nil(p.gold_text), select: p.gold_text)

      assert Enum.sort(imported) == Enum.sort(Enum.map(Evals.gold_pages(), & &1.ground_truth))
    end
  end

  describe "gold-only items" do
    setup do
      Repo.insert!(%Item{
        id: "gold-holder",
        label: "gold",
        manifest_url: "https://example.org/g.json",
        status: "gold"
      })

      Repo.insert!(%Page{
        item_id: "gold-holder",
        canvas_index: 0,
        status: "gold",
        gold_text: "Answer",
        image_service: "https://iiif.example.org/g"
      })

      :ok
    end

    test "the item page is a 404", %{conn: conn} do
      assert_raise Ecto.NoResultsError, fn -> live(conn, ~p"/items/gold-holder") end
      assert_raise Ecto.NoResultsError, fn -> Library.get_item_summary!("gold-holder") end
    end

    test "every download and IIIF document is a 404", %{conn: conn} do
      for path <- [
            ~p"/items/gold-holder/pages.jsonl",
            ~p"/items/gold-holder/text.txt",
            ~p"/items/gold-holder/annotations.json",
            ~p"/iiif/items/gold-holder/manifest.json",
            ~p"/iiif/items/gold-holder/canvas/0/annotations.json"
          ] do
        assert json_response(get(conn, path), 404) == %{"error" => "not_found"}, path
      end
    end

    test "collection exports never include it" do
      Repo.insert!(%Item{
        id: "open-item",
        label: "Open",
        manifest_url: "https://example.org/o.json"
      })

      c = Repo.insert!(%Collection{slug: "mixed", title: "Mixed", filter: "Mixed"})

      for id <- ["gold-holder", "open-item"],
          do: Repo.insert!(%CollectionItem{collection_id: c.id, item_id: id})

      assert Library.collection_item_ids(c.id) == ["open-item"]
    end

    test "nor do listings or the activity feed", %{conn: conn} do
      ids = Enum.map(Library.Browse.list(Library.Browse.parse(%{})).entries, & &1.id)
      refute "gold-holder" in ids
      {:ok, _view, html} = live(conn, ~p"/")
      refute html =~ "gold-holder"
      assert Volunteer.summary().recent == []
    end
  end
end
