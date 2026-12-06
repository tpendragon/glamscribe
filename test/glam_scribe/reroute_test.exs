defmodule GlamScribe.RerouteTest do
  # shared sandbox: after_approval/0 reads in a task of its own
  use GlamScribe.DataCase, async: false

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{PageRouter, Repo, Reroute}
  alias GlamScribe.Library.Page

  # a handwritten card the layout model called a table: sorted when tables
  # came before handwriting, the route a stale table route
  defp stale_route do
    %{
      "scripts" => ["latin"],
      "material" => "handwritten_modern",
      "layout" => "table_or_toc",
      "has_text" => true,
      "rotate" => 0,
      "language" => "English",
      "pipeline" => "browser-lighton3-1b",
      "reason" => "Table or table of contents",
      "routed_by" => "tab"
    }
  end

  defp page!(item, i, attrs \\ []) do
    Repo.insert!(
      struct(
        %Page{item_id: item.id, canvas_index: i, status: "offered", route: stale_route()},
        attrs
      )
    )
  end

  defp book,
    do:
      item!(
        id: "book-#{System.unique_integer([:positive])}",
        pages: 0,
        route: %{"language" => "English"}
      )

  test "waiting pages in every item follow the routing table; others are left alone" do
    a = book()
    b = book()
    waiting = [page!(a, 0), page!(b, 0)]
    done = page!(a, 1, status: "done")
    chosen = page!(b, 1, route: Map.put(stale_route(), "routed_by", "operator"))

    assert Reroute.all() == 2

    for p <- waiting do
      route = Repo.reload!(p).route
      assert route["pipeline"] == "browser-chandra2"
      assert route["reason"] =~ "Modern handwriting"
      assert route["routed_by"] == "tab"
    end

    assert Repo.reload!(done).route == stale_route()
    assert Repo.reload!(chosen).route["pipeline"] == "browser-lighton3-1b"

    # nothing left to change
    assert Reroute.all() == 0
  end

  test "in the background" do
    p = page!(book(), 0)
    GlamScribe.TestEnv.put_env(:reroute_after_approval, :async)
    {:ok, pid} = Reroute.after_approval()
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

    assert Repo.reload!(p).route["pipeline"] ==
             PageRouter.redecide(stale_route(), :volunteer, %{language: "English", metadata: %{}})[
               "pipeline"
             ]
  end
end
