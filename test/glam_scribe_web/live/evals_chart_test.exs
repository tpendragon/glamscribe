defmodule GlamScribeWeb.EvalsChartTest do
  # a temporary eval set through app env
  use GlamScribeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import GlamScribe.TaskHelpers

  setup do
    # an Arabic manuscript page (by its answer key) filed under English print,
    # next to a plain English page: the category routes two ways
    eval_set([
      %{id: "ar_manuscript__f28edcde_005", category: "en_print", gt: "x"},
      %{id: "en_print__zz_001", category: "en_print", gt: "y"}
    ])

    eval_run!(%{
      pipeline: "glm",
      summary: %{
        "overall" => %{"cer" => 1.5},
        "by_category" => %{"en_print" => %{"cer" => 1.5, "sec_per_page" => 2.0}}
      }
    })

    :ok
  end

  test "a category routed several ways counts each route", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals")
    assert has_element?(view, "#route-volunteer span[id^='route-volunteer-en_print-']", "×1")
  end

  test "bars past the scale are capped and labelled with their value", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals")
    assert has_element?(view, "#cer-chart text", "150.0% ›")
  end
end
