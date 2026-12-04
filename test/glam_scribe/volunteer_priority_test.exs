defmodule GlamScribe.VolunteerPriorityTest do
  @moduledoc "Work is handed out from the book nearest to finished first."
  use GlamScribe.DataCase, async: true

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  @browser "browser-lighton3-1b"

  # a book of `n` pages, the first `done` of them read, the rest offered
  defp book(id, n, done, route) do
    item = item!(id: id, pages: n, done: done, pipeline: "auto", route: %{"direction" => "ltr"})

    from(p in Page, where: p.item_id == ^id and p.status == "pending")
    |> Repo.update_all(set: [status: "offered", route: route])

    item
  end

  # "a-short" is the smaller book, but "z-long" has fewer pages left
  defp books(route) do
    short = book("a-short", 3, 0, route)
    long = book("z-long", 6, 4, route)
    assert Repo.get!(Item, long.id).pages_done == 4
    %{short: short, long: long}
  end

  defp leased(worker, opts) do
    {:ok, %{page_id: id}} = Volunteer.lease(worker, opts)
    page = Repo.get!(Page, id)
    {page.item_id, page.canvas_index}
  end

  test "readers get pages from the book with the fewest pages left, in page order" do
    books(%{"pipeline" => @browser})

    assert for(w <- ~w(ann bo cy di ed), do: leased(w, pipelines: [@browser])) ==
             [{"z-long", 4}, {"z-long", 5}, {"a-short", 0}, {"a-short", 1}, {"a-short", 2}]

    assert Volunteer.lease("fay", pipelines: [@browser]) == :none
  end

  test "sorters get pages from the book with the fewest pages left" do
    books(nil)
    assert leased("ann", pipelines: [], tasks: ["route"]) == {"z-long", 4}
  end

  test "a book that isn't in progress isn't handed out, but a stale \"queued\" one is" do
    books(%{"pipeline" => @browser})
    Repo.update_all(Item, set: [status: "done"])
    assert Volunteer.lease("ann", pipelines: [@browser]) == :none

    Repo.update_all(from(i in Item, where: i.id == "a-short"), set: [status: "queued"])
    assert leased("ann", pipelines: [@browser]) == {"a-short", 0}
  end
end
