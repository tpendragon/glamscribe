defmodule GlamScribeWeb.EvalCategoryLiveTest do
  # a temporary eval set through app env
  use GlamScribeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import GlamScribe.TaskHelpers

  setup do
    eval_set([
      %{id: "en_print__a_001", category: "en_print", gt: "abc"},
      %{id: "en_print__a_002", category: "en_print", gt: "de"},
      %{id: "en_print__a_003", category: "en_print"},
      %{id: "ru_print__b_001", category: "ru_print", gt: "жз"}
    ])

    good =
      eval_run!(%{pipeline: "glm", config: %{"layout" => true}}, [
        {"en_print__a_001", "en_print", 0.01, ""},
        {"en_print__a_002", "en_print", 0.02, ""}
      ])

    fair =
      eval_run!(%{pipeline: "qwen", config: %{"layout" => false}}, [
        {"en_print__a_001", "en_print", 0.1, ""}
      ])

    poor = eval_run!(%{pipeline: "p3"}, [{"en_print__a_001", "en_print", 0.2, ""}])
    bad = eval_run!(%{pipeline: "p4"}, [{"en_print__a_001", "en_print", 0.5, ""}])
    _other = eval_run!(%{pipeline: "p5"}, [{"ru_print__b_001", "ru_print", 0.0, ""}])

    %{good: good, fair: fair, poor: poor, bad: bad}
  end

  test "pages of the category and every pipeline's latest CER per page", %{conn: conn} = runs do
    {:ok, view, _} = live(conn, ~p"/evals/categories/en_print")

    assert has_element?(view, "#category-page-en_print__a_001", "3 GT chars")
    assert has_element?(view, "#category-page-en_print__a_003", "0 GT chars")
    refute has_element?(view, "#category-page-ru_print__b_001")
    assert has_element?(view, "#category-nav a.bg-stone-800", "en print")
    assert has_element?(view, "#category-nav a", "ru print")

    %{good: good, fair: fair, poor: poor, bad: bad} = runs
    assert has_element?(view, "#category-row-#{good.id}", "glm")
    assert has_element?(view, "#category-mean-#{good.id}.bg-emerald-100", "0.015")
    assert has_element?(view, "#category-cell-#{good.id}-en_print__a_002 a", "0.020")
    assert has_element?(view, "#category-cell-#{good.id}-en_print__a_003", "–")
    assert has_element?(view, "#category-row-#{fair.id}", "qwen (whole page)")
    assert has_element?(view, "#category-mean-#{fair.id}.bg-lime-100")
    assert has_element?(view, "#category-mean-#{poor.id}.bg-amber-100")
    assert has_element?(view, "#category-mean-#{bad.id}.bg-red-100")

    view |> element("#category-nav a", "ru print") |> render_click()
    assert_redirect(view, ~p"/evals/categories/ru_print")
  end
end
