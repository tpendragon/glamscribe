defmodule GlamScribeWeb.EvalsLiveTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GlamScribe.Evals
  alias GlamScribe.Evals.{Result, Run}
  alias GlamScribe.Repo

  setup do
    page = Evals.pages() |> Enum.find(& &1.ground_truth)

    summary = fn cer ->
      m = %{"cer" => cer, "wer" => cer, "bow_f1" => 0.9, "sec_per_page" => 5.0, "pages" => 1}
      %{"overall" => m, "by_category" => %{page.category => m}}
    end

    whole =
      Repo.insert!(%Run{
        pipeline: "glm",
        notes: "whole",
        status: "done",
        config: %{"layout" => false},
        summary: summary.(0.2)
      })

    layout =
      Repo.insert!(%Run{
        pipeline: "glm",
        notes: "with layout",
        status: "done",
        config: %{"layout" => true},
        summary: summary.(0.05)
      })

    for run <- [whole, layout] do
      Repo.insert!(%Result{
        eval_run_id: run.id,
        page_key: page.id,
        category: page.category,
        cer: run.summary["overall"]["cer"],
        wer: 0.1,
        bow_f1: 0.9,
        elapsed_ms: 5000,
        output: "#{run.notes} " <> String.slice(page.ground_truth, 0, 200),
        regions: [],
        stats: %{}
      })
    end

    %{page: page, whole: whole, layout: layout}
  end

  test "dashboard shows runs and a matrix row per pipeline+layout mode", %{
    conn: conn,
    whole: whole,
    layout: layout
  } do
    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#runs-#{whole.id}")
    assert has_element?(view, "#runs-#{layout.id}")
    assert has_element?(view, "#matrix-glm-true", "glm (layout)")
    assert has_element?(view, "#matrix-glm-false", "glm (whole page)")
    assert has_element?(view, "#cer-chart")
  end

  test "the matrix shows where the router sends each category", %{conn: conn} do
    page = Evals.pages() |> Enum.find(& &1.ground_truth)
    {:ok, view, _html} = live(conn, ~p"/evals")
    assert has_element?(view, "#route-volunteer")
    assert has_element?(view, "#route-accurate")

    for {profile, routes} <- Evals.routes()[page.category],
        {pipeline, _} <- routes do
      assert has_element?(view, "#route-#{profile}-#{page.category}-#{pipeline}")
    end
  end

  test "run detail lists results linking to the page comparison", %{
    conn: conn,
    whole: whole,
    page: page
  } do
    {:ok, view, _html} = live(conn, ~p"/evals/runs/#{whole.id}")
    assert has_element?(view, "#results a[href='/evals/pages/#{page.id}?run=#{whole.id}']")
  end

  test "page comparison shows ground truth, output, diff and run switcher",
       %{conn: conn, whole: whole, layout: layout, page: page} do
    {:ok, view, _html} = live(conn, ~p"/evals/pages/#{page.id}?run=#{whole.id}")
    assert has_element?(view, "#ground-truth")
    assert has_element?(view, "#run-output", "whole")
    assert has_element?(view, "#word-diff span.bg-emerald-100", "whole")

    view |> element("#page-run-#{layout.id}") |> render_click()
    assert_patch(view, ~p"/evals/pages/#{page.id}?run=#{layout.id}")
    assert has_element?(view, "#run-output", "with layout")
  end

  test "the diff uses the reading the score used for ⟦optional⟧ spans", %{conn: conn} do
    run =
      Repo.insert!(%Run{
        pipeline: "dots",
        status: "done",
        config: %{"layout" => false},
        summary: %{}
      })

    page = Enum.find(Evals.pages(), &(&1.id == "en_typescript__e7b4db01_001"))
    assert page.ground_truth =~ "⟦Carl Van Doren"
    # the output keeps the (struck-through) address block, as dots.mocr did
    output = Regex.replace(~r/[⟦⟧]/u, page.ground_truth, "")

    Repo.insert!(%Result{
      eval_run_id: run.id,
      page_key: page.id,
      category: page.category,
      cer: 0.0,
      wer: 0.0,
      bow_f1: 1.0,
      elapsed_ms: 1000,
      output: output,
      regions: [],
      stats: %{}
    })

    {:ok, view, _html} = live(conn, ~p"/evals/pages/#{page.id}?run=#{run.id}")
    assert has_element?(view, "#optional-note")
    refute has_element?(view, "#word-diff span.bg-red-100")
    refute has_element?(view, "#word-diff span.bg-emerald-100")
  end

  test "without a run the page shows the latest result; regions can be hidden", %{
    conn: conn,
    page: page
  } do
    run = Repo.insert!(%Run{pipeline: "boxes", status: "done", config: %{}, summary: %{}})

    Repo.insert!(%Result{
      eval_run_id: run.id,
      page_key: page.id,
      category: page.category,
      cer: 0.5,
      output: "boxed",
      regions: [%{"bbox" => [0, 0, 10, 10], "label" => "text", "order" => 0}],
      stats: %{"flagged" => 2, "error" => "timeout"}
    })

    {:ok, view, _html} = live(conn, ~p"/evals/pages/#{page.id}")
    assert has_element?(view, "#run-output", "boxed")
    assert has_element?(view, "#toggle-boxes .hero-eye")
    view |> element("#toggle-boxes") |> render_click()
    assert has_element?(view, "#toggle-boxes .hero-eye-slash")

    {:ok, view, _html} = live(conn, ~p"/evals/runs/#{run.id}")
    assert has_element?(view, "#results", "2 flagged")
    assert has_element?(view, "#results span[title='timeout']", "error")
  end

  test "a run loaded without its text says so instead of an empty diff", %{
    conn: conn,
    page: page
  } do
    run = Repo.insert!(%Run{pipeline: "scores-only", status: "done", config: %{}, summary: %{}})

    Repo.insert!(%Result{
      eval_run_id: run.id,
      page_key: page.id,
      category: page.category,
      cer: 0.1,
      regions: [],
      stats: %{}
    })

    {:ok, view, _html} = live(conn, ~p"/evals/pages/#{page.id}?run=#{run.id}")
    assert has_element?(view, "#output-missing")
    refute has_element?(view, "#run-output")
    refute has_element?(view, "#word-diff")
  end

  test "a page no run has read yet has nothing to compare", %{conn: conn, page: page} do
    other = Evals.pages() |> Enum.find(&(&1.ground_truth && &1.id != page.id))
    {:ok, view, _html} = live(conn, ~p"/evals/pages/#{other.id}?run=x")
    assert has_element?(view, "#ground-truth")
    refute has_element?(view, "#run-output")
  end

  test "unknown eval page redirects to the dashboard", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/evals"}}} = live(conn, ~p"/evals/pages/nope")
  end
end
