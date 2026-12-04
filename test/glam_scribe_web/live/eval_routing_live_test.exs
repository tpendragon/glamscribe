defmodule GlamScribeWeb.EvalRoutingLiveTest do
  # approvals write a temporary approved table through app env
  use GlamScribeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GlamScribe.Evals
  alias GlamScribe.Evals.{Result, Run}
  alias GlamScribe.Repo

  setup do
    path = Path.join(System.tmp_dir!(), "approved_#{System.unique_integer([:positive])}.json")
    GlamScribe.TestEnv.put_env(:routing_approved, path)
    on_exit(fn -> File.rm(path) end)

    # English print: Chandra 0.02, browser Chandra 2 0.05 (outside the bar, but
    # the only browser read: volunteers read in browsers only)
    pages =
      Evals.pages() |> Enum.filter(&(&1.ground_truth && &1.category in ~w(en_print en_pamphlet)))

    for {pipeline, config, cer} <- [
          {"chandra-page-gguf-q8", %{"layout" => true}, 0.02},
          {"browser-chandra2",
           %{
             "browser" => true,
             "read" => %{"mode" => "page", "max_side" => 2000, "max_pixels" => 2_600_000}
           }, 0.05}
        ] do
      run = Repo.insert!(%Run{pipeline: pipeline, status: "done", config: config})

      for p <- pages do
        Repo.insert!(%Result{
          eval_run_id: run.id,
          page_key: p.id,
          category: p.category,
          cer: cer,
          stats: %{"ref_chars" => 100}
        })
      end
    end

    %{path: path}
  end

  @tag :admin
  test "shows approved vs proposed per kind of page and approves a change", %{
    conn: conn,
    path: path
  } do
    {:ok, view, _} = live(conn, ~p"/evals/routing")
    assert has_element?(view, "#cell-english-print", "English print")
    assert has_element?(view, "#cell-english-print", "0.050")
    assert has_element?(view, "#approve-english-print")
    assert has_element?(view, "#approve-all", "1")
    # kinds with no eval pages say so
    assert has_element?(view, "#cell-other", "no eval pages")

    view |> element("#approve-english-print") |> render_click()
    assert render(view) =~ "Approved: english-print"
    refute has_element?(view, "#approve-english-print")
    assert has_element?(view, "#cell-english-print", "agrees")

    assert [%{volunteer: "browser-chandra2", approved_by: "web:admin@example.com"}] =
             GlamScribe.RoutingPolicy.history("english-print")

    refute File.exists?(path)
  end

  @tag :admin
  test "admins can approve everything at once", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals/routing")
    view |> element("#approve-all") |> render_click()
    assert render(view) =~ "Approved: "
    refute has_element?(view, "#approve-all")
  end

  test "the public sees the evidence but no approve buttons", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals/routing")
    assert has_element?(view, "#cell-english-print", "0.050")
    refute has_element?(view, "#approve-english-print")
    refute has_element?(view, "#approve-all")
  end

  @tag :admin
  test "approving a cell that agrees already approves nothing", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals/routing")
    render_click(view, "approve", %{"cell" => "cjk-other"})
    assert has_element?(view, "#flash-info", "Nothing to approve.")
  end

  test "browser candidates show their read options, whatever they are", %{conn: conn} do
    pages =
      Evals.pages() |> Enum.filter(&(&1.ground_truth && &1.category in ~w(en_print en_pamphlet)))

    for {pipeline, read, cer} <- [
          {"browser-x", nil, 0.03},
          {"browser-y", %{"mode" => "odd", "max_new_tokens" => 500}, 0.04},
          {"browser-z", %{"mode" => "page", "max_side" => 2000, "dry" => false}, 0.02}
        ] do
      run =
        Repo.insert!(%Run{
          pipeline: pipeline,
          status: "done",
          config: %{"browser" => true, "read" => read}
        })

      for p <- pages do
        Repo.insert!(%Result{
          eval_run_id: run.id,
          page_key: p.id,
          category: p.category,
          cer: cer,
          stats: %{"ref_chars" => 100}
        })
      end
    end

    {:ok, view, _} = live(conn, ~p"/evals/routing")
    assert has_element?(view, "#cell-english-print li", "(browser, )")
    assert has_element?(view, "#cell-english-print li", "· ≤500 tok)")
    assert has_element?(view, "#cell-english-print li", "page 2000 px · no DRY)")
  end

  test "approve events sent by hand are refused for the public", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals/routing")
    render_click(view, "approve", %{"cell" => "english-print"})
    assert has_element?(view, "#flash-error", "Only admins")
    render_click(view, "approve-all", %{})
    assert GlamScribe.RoutingPolicy.history("english-print") == []
  end

  test "a session for an email no longer on the admin list is anonymous", %{conn: conn} do
    {:ok, view, _} = live(log_in_admin(conn, "former@example.com"), ~p"/evals/routing")
    refute has_element?(view, "#approve-all")
    render_click(view, "approve-all", %{})
    assert GlamScribe.RoutingPolicy.history("english-print") == []
  end

  test "the evals dashboard links to the review", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals")
    assert has_element?(view, "#routing-review-link[href='/evals/routing']")
  end
end
