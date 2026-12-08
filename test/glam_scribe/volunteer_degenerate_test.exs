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

  test "a read stuck on one token from the first (\"热线\", 1024 tokens) is rejected", %{page: page} do
    {:ok, _} = Volunteer.lease("odd-gpu", browser_only: true)
    stuck = %{lighton("热线") | provenance: %{"device" => "webgpu", "new_tokens" => 1024}}

    assert {:ok, c} = Volunteer.submit("odd-gpu", page.id, stuck, browser_only: true)
    assert c.status == "rejected" and c.text == "热线"
    assert %{status: "offered", text: nil} = Repo.get!(Page, page.id)

    # the same model reading the page through
    {:ok, _} = Volunteer.lease("good-gpu", browser_only: true)

    good = %{
      lighton(String.duplicate("Policy of Assurance. ", 120))
      | provenance: %{"new_tokens" => 1024}
    }

    assert {:ok, %{status: "accepted"}} =
             Volunteer.submit("good-gpu", page.id, good, browser_only: true)
  end

  describe "reoffer_stuck/0, for pages accepted before stuck reads were refused" do
    defp accepted!(page, worker, text, tokens) do
      Repo.insert!(%Contribution{
        page_id: page.id,
        worker: worker,
        pipeline: "browser-lighton3-1b",
        text: text,
        provenance: %{"device" => "webgpu", "new_tokens" => tokens},
        status: "accepted"
      })

      page
      |> Ecto.Changeset.change(
        status: "done",
        text: text,
        pipeline: "volunteer:browser-lighton3-1b"
      )
      |> Repo.update!()
    end

    defp page!(item, i),
      do:
        Repo.insert!(%Page{
          item_id: item.id,
          canvas_index: i,
          image_service: "https://iiif.example.org/p#{i}",
          status: "done",
          route: %{"pipeline" => "browser-lighton3-1b"}
        })

    test "rejects the reading and offers the page to others", %{item: item, page: page} do
      stuck = accepted!(page, "odd-gpu", "热线", 1024)
      good = accepted!(page!(item, 1), "good-gpu", String.duplicate("Policy ", 400), 1024)
      short = accepted!(page!(item, 2), "good-gpu", "14", 6)
      # (no token count: a command-line worker's)
      cli = accepted!(page!(item, 3), "cli", "热线", nil)
      # cut off by its token limit, not cut as a loop
      cut_off = accepted!(page!(item, 4), "good-gpu", "<table>", 8192)

      Repo.update_all(where(Contribution, page_id: ^cut_off.id),
        set: [provenance: %{"new_tokens" => 8192, "truncated" => true}]
      )

      assert Volunteer.reoffer_stuck() == 1
      assert %{status: "offered", text: nil} = Repo.get!(Page, stuck.id)
      assert Repo.get_by!(Contribution, page_id: stuck.id).status == "rejected"
      for p <- [good, short, cli, cut_off], do: assert(%{status: "done"} = Repo.get!(Page, p.id))

      # its reader doesn't get it back
      assert Volunteer.lease("odd-gpu", browser_only: true) == :none
      assert Volunteer.reoffer_stuck() == 0
    end

    test "leaves a page that turned away enough readings already", %{page: page} do
      for w <- ["a", "b"],
          do:
            Repo.insert!(%Contribution{
              page_id: page.id,
              worker: w,
              pipeline: "browser-lighton3-1b",
              text: "!",
              status: "rejected"
            })

      accepted!(page, "c", "热线", 1024)
      assert Volunteer.reoffer_stuck() == 0
      assert %{status: "done"} = Repo.get!(Page, page.id)
    end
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
