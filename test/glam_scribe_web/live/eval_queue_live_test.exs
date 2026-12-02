defmodule GlamScribeWeb.EvalQueueLiveTest do
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias GlamScribe.Evals.{Result, Run}
  alias GlamScribe.{Evals, Repo}

  test "shows runs in progress and recently finished ones, and refreshes", %{conn: conn} do
    running = Repo.insert!(%Run{pipeline: "glm", status: "running", notes: "half way"})
    page = Evals.pages() |> Enum.find(& &1.ground_truth)
    Repo.insert!(%Result{eval_run_id: running.id, page_key: page.id, category: page.category})

    done =
      Repo.insert!(%Run{
        pipeline: "qwen",
        status: "done",
        summary: %{"overall" => %{"cer_w" => 0.12, "sec_per_page" => 3.5}}
      })

    {:ok, view, _} = live(conn, ~p"/evals/queue")
    assert has_element?(view, "#running-#{running.id}", "1 / #{Evals.total_pages()} pages")
    assert has_element?(view, "#running-#{running.id}", "half way")
    assert has_element?(view, "#recent-#{done.id}", "cer_w 0.12 · 3.5 s/page")

    Repo.insert!(%Run{pipeline: "late", status: "done"})
    send(view.pid, :refresh)
    assert has_element?(view, "#recent-runs li", "late")
    assert has_element?(view, "#recent-runs li", "cer_w –")
  end

  @tag :admin
  test "blank notes are stored as none; whole-page runs say so", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals/queue")

    view
    |> form("#enqueue-form", %{"pipeline" => "glm", "notes" => "", "layout" => "false"})
    |> render_submit()

    [job] = Evals.queued_jobs()
    assert job.args["notes"] == nil
    assert job.args["layout"] == false
    assert has_element?(view, "#job-#{job.id}", "whole page")
  end
end
