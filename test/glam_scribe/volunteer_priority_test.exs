defmodule GlamScribe.VolunteerPriorityTest do
  @moduledoc "Work is handed out from the book nearest to finished first."
  use GlamScribe.DataCase, async: true

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.Page

  @browser "browser-lighton3-1b"

  defp book(id), do: item!(id: id, pages: 0, pipeline: "auto", route: %{"direction" => "ltr"})

  defp page!(item, i, attrs) do
    Repo.insert!(
      struct(
        %Page{
          item_id: item.id,
          canvas_index: i,
          image_service: "https://iiif.example.org/#{item.id}/#{i}",
          width: 1000,
          height: 1400,
          status: "offered"
        },
        attrs
      )
    )
  end

  # "a-long" sorts first by id, with two pages left; "z-short" has one
  # page left (finished pages and hidden test pages don't count)
  defp books(route) do
    long = book("a-long")
    short = book("z-short")
    for i <- 0..1, do: page!(long, i, route: route)
    for i <- 0..2, do: page!(short, i, status: "done", text: "read", route: route)
    for i <- 4..6, do: page!(short, i, gold_text: "known", route: route)
    left = page!(short, 3, route: route)
    %{long: long, left: left}
  end

  test "a reader gets the page of the book with the fewest pages left" do
    %{left: left, long: long} = books(%{"pipeline" => @browser})

    assert {:ok, %{page_id: id}} = Volunteer.lease("ann", pipelines: [@browser])
    assert id == left.id

    # then the hidden test pages of that book, and the next book
    ids =
      for w <- ~w(bo cy di ed fay) do
        {:ok, %{page_id: id}} = Volunteer.lease(w, pipelines: [@browser])
        Repo.get!(Page, id)
      end

    assert Enum.map(ids, &{&1.item_id, &1.canvas_index}) ==
             [{"z-short", 4}, {"z-short", 5}, {"z-short", 6}, {long.id, 0}, {long.id, 1}]
  end

  test "a sorter gets the page of the book with the fewest pages left" do
    %{left: left} = books(nil)

    assert {:ok, %{page_id: id}} = Volunteer.lease("ann", pipelines: [], tasks: ["route"])
    assert id == left.id
  end
end
