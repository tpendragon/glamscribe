defmodule GlamScribeWeb.ItemLiveBadRowsTest do
  @moduledoc "Rows stored before submissions were validated still render."
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import GlamScribe.LibraryFixtures
  import Ecto.Query

  alias GlamScribe.Repo
  alias GlamScribe.Library.Page

  test "bad region and stats types don't crash the reader", %{conn: conn} do
    item!(id: "vandal", pages: 1)

    Repo.update_all(from(p in Page, where: p.item_id == "vandal"),
      set: [
        status: "done",
        pipeline: "volunteer:browser-glm",
        text: "Whole page",
        regions: [
          %{"bbox" => [0, 0, 10, 10], "label" => "text", "text" => %{"x" => 1}, "order" => 0},
          %{
            "bbox" => [0, 10, 10, 20],
            "label" => "text",
            "text" => "Readable",
            "order" => 1,
            "model" => "glm",
            "tier" => 1,
            "attempts" => [
              %{"tier" => 1, "model" => "glm", "ok" => true, "ms" => 12, "flags" => ["a"]},
              %{"tier" => 2, "model" => "x", "ok" => false}
            ]
          },
          %{
            "bbox" => [0, 20, 10, 30],
            "label" => "text",
            "text" => "Model kept out",
            "model" => %{"m" => 1}
          }
        ],
        stats: %{"elapsed_ms" => 1.5, "flagged" => %{"n" => 1}, "runtime" => ["x"]}
      ]
    )

    # the attempts are a diagnostic, shown to admins
    {:ok, view, _} = live(log_in_admin(conn), ~p"/items/vandal")
    assert has_element?(view, "#block-1", "Readable")
    assert has_element?(view, "#block-1 [title*='t1 glm: ok 12ms']")
    assert has_element?(view, "#block-1 [title*='t2 x: rejected']")
    assert has_element?(view, "#block-2", "Model kept out")
    refute render(view) =~ "flagged"

    {:ok, view, _} = live(conn, ~p"/items/vandal")
    assert has_element?(view, "#block-1", "Readable")
    refute has_element?(view, "#block-1 [title*='t1 glm']")
    assert has_element?(view, "#page-pipeline", "Read by GLM-OCR in the browser")
  end
end
