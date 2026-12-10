defmodule GlamScribe.VolunteerRecleanTest do
  # Chandra readings stored before HtmlText kept a table's row on one line
  # (a ledger read with a <td> a line came out a cell a line) are prepared
  # again from their raw output.
  use GlamScribe.DataCase, async: true
  @moduletag :capture_log

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.Page
  alias GlamScribe.Volunteer.Contribution

  @chandra "browser-chandra2"
  @raw ~s|<div data-bbox="10 10 990 990" data-label="Table"><table>\n<tr>\n<td>Dec 25</td>\n<td>New St</td>\n</tr>\n</table></div>|
  # what the cleanup stored before
  @old "Dec 25 |\nNew St |"
  @layout %{"bbox" => [0, 0, 2000, 1000], "label" => "table", "order" => 0}

  setup do
    item = item!(id: "ledger-item", pages: 0)
    %{item: item}
  end

  # a page done with a reading of `raw` stored as `text`
  defp read!(item, i, worker, raw, text, opts \\ []) do
    page =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: i,
        image_service: "https://iiif.example.org/l#{i}",
        width: 2000,
        height: 3000,
        status: "done",
        pipeline: "volunteer:" <> Keyword.get(opts, :pipeline, @chandra),
        text: Keyword.get(opts, :page_text, text),
        regions: [@layout],
        stats: %{"worker" => worker},
        route: %{"pipeline" => @chandra}
      })

    c =
      Repo.insert!(%Contribution{
        page_id: page.id,
        worker: worker,
        pipeline: Keyword.get(opts, :pipeline, @chandra),
        text: text,
        regions: [@layout],
        raw_gz: if(raw != text, do: :zlib.gzip(raw)),
        status: Keyword.get(opts, :status, "accepted")
      })

    {page, c}
  end

  test "a table read a cell a line is cleaned again, the page with it", %{item: item} do
    {page, c} = read!(item, 0, "ann", @raw, @old)

    assert Volunteer.reclean_tables() == 1

    assert %{text: "Dec 25 | New St |", regions: regions} = Repo.get!(Contribution, c.id)
    assert %{text: "Dec 25 | New St |", regions: ^regions} = Repo.get!(Page, page.id)
    # the layout box kept, and the model's block placed with its text
    assert [%{"label" => "table"}, %{"source" => "model", "text" => "Dec 25 | New St |"}] =
             regions

    # nothing left to do
    assert Volunteer.reclean_tables() == 0
  end

  test "a page showing another reading keeps it; the reading is cleaned", %{item: item} do
    {page, c} = read!(item, 0, "ann", @raw, @old, page_text: "Dec 25, New St")

    assert Volunteer.reclean_tables() == 1
    assert Repo.get!(Contribution, c.id).text == "Dec 25 | New St |"
    assert Repo.get!(Page, page.id).text == "Dec 25, New St"
  end

  test "readings without tables, raw output, or a live status are left", %{item: item} do
    # unchanged by the cleanup: no raw copy kept
    {_, plain} = read!(item, 0, "ann", "A | B |", "A | B |")
    {_, rejected} = read!(item, 1, "bob", @raw, @old, status: "rejected")
    {_, lighton} = read!(item, 2, "cy", @raw, @old, pipeline: "browser-lighton3-1b")
    # cleaned correctly already
    {_, fine} = read!(item, 3, "dee", @raw, "Dec 25 | New St |")

    assert Volunteer.reclean_tables() == 0

    for {c, text} <- [
          {plain, "A | B |"},
          {rejected, @old},
          {lighton, @old},
          {fine, "Dec 25 | New St |"}
        ],
        do: assert(Repo.get!(Contribution, c.id).text == text)
  end
end
