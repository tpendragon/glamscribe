defmodule GlamScribe.VolunteerDegenerateTest do
  # A browser whose GPU computes NaN logits reads every page as "!" (greedy
  # decoding picks token 0, which is "!" in LightOnOCR's tokenizer): such a
  # reading is kept as rejected and the page goes back to other volunteers.
  use GlamScribe.DataCase, async: true
  @moduletag :capture_log

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.Page
  alias GlamScribe.Volunteer.Contribution

  setup do
    item = item!(id: "bang-item", label: "Policy", pages: 0, pipeline: "auto")

    page =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 0,
        image_service: "https://iiif.example.org/bang",
        status: "pending"
      })

    Volunteer.offer_item(item.id)
    Repo.update_all(Page, set: [route: %{"pipeline" => "browser-lighton3-1b"}])
    %{item: item, page: page}
  end

  defp lighton(text),
    do: %{text: text, pipeline: "browser-lighton3-1b", provenance: %{"device" => "webgpu"}}

  defp read(worker, text, page) do
    {:ok, u} = Volunteer.lease(worker, browser_only: true)
    assert u.page_id == page.id
    Volunteer.submit(worker, page.id, lighton(text), browser_only: true)
  end

  test "a reading of only \"!\" is kept as rejected and the page offered to someone else",
       %{page: page} do
    Volunteer.subscribe()
    assert {:ok, c} = read("bad-gpu", "!", page)
    assert c.status == "rejected" and c.text == "!"
    assert c.provenance["device"] == "webgpu"

    p = Repo.get!(Page, page.id)
    assert p.status == "offered" and is_nil(p.leased_by) and is_nil(p.text)
    # not in the activity feed
    refute_received {:contribution, %{worker: "bad-gpu"}}

    # its reader doesn't get it back; another volunteer does
    assert Volunteer.lease("bad-gpu", browser_only: true) == :none
    assert {:ok, good} = read("good-gpu", "Policy of Assurance", page)
    assert good.status == "accepted"
    assert Repo.get!(Page, page.id).text == "Policy of Assurance"
    assert_received {:contribution, %{worker: "good-gpu", status: "accepted"}}
  end

  test "after degenerate_retries rejections a page takes the reading, so it can't go round everyone",
       %{page: page} do
    assert Volunteer.degenerate_retries() == 2
    assert {:ok, %{status: "rejected"}} = read("a", "!", page)
    assert {:ok, %{status: "rejected"}} = read("b", "...\n...", page)
    # (a show-through sheet some model always reads as dots)
    assert {:ok, %{status: "accepted"}} = read("c", "...", page)
    assert %{status: "done", text: "..."} = Repo.get!(Page, page.id)
    assert Repo.aggregate(Contribution, :count) == 3
  end

  test "a blank page's empty reading and short real text are accepted", %{item: item, page: page} do
    assert {:ok, %{status: "accepted", text: ""}} = read("a", "", page)

    p2 =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 1,
        image_service: "https://iiif.example.org/p2",
        status: "pending",
        route: %{"pipeline" => "browser-lighton3-1b"}
      })

    Volunteer.offer_item(item.id, 1, [1])

    assert {:ok, %{status: "accepted", text: "14"}} = read("b", "14", p2)
  end

  test "a degenerate gold reading is scored, not turned away", %{page: page} do
    page
    |> Ecto.Changeset.change(gold_text: "Policy of Assurance", status: "gold")
    |> Repo.update!()

    {:ok, u} = Volunteer.lease("bad-gpu", browser_only: true, gold: true)
    assert u.page_id == page.id

    assert {:ok, %{status: "gold", agreement_cer: cer}} =
             Volunteer.submit("bad-gpu", page.id, lighton("!"), browser_only: true)

    assert cer > 0.9
  end
end
