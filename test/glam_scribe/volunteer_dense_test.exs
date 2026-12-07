defmodule GlamScribe.VolunteerDenseTest do
  # A page too dense for one reading (a catalogue of ~300 songs in three
  # columns): a browser's reading runs to its token limit and stops mid-row.
  # The reading is set aside and the page read again in tiles.
  use GlamScribe.DataCase, async: true
  @moduletag :capture_log

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{PageRouter, Repo, Volunteer}
  alias GlamScribe.Library.Page
  alias GlamScribe.Volunteer.Contribution

  doctest PageRouter, only: [dense: 1]

  @route %{
    "pipeline" => "browser-lighton3-1b",
    "reason" => "Table or table of contents",
    "read" => %{"mode" => "page", "max_side" => 1540, "max_new_tokens" => 8192}
  }

  setup do
    item = item!(id: "dense-item", label: "Ballads", pages: 0, pipeline: "auto")

    page =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 0,
        image_service: "https://iiif.example.org/dense",
        status: "pending"
      })

    Volunteer.offer_item(item.id)
    Repo.update_all(Page, set: [route: @route])
    %{page: page}
  end

  defp reading(text, prov, pipeline \\ "browser-lighton3-1b"),
    do: %{text: text, pipeline: pipeline, provenance: Map.merge(%{"device" => "webgpu"}, prov)}

  defp read(worker, page, attrs) do
    {:ok, u} = Volunteer.lease(worker, browser_only: true)
    assert u.page_id == page.id
    {u, Volunteer.submit(worker, page.id, attrs, browser_only: true)}
  end

  test "a reading cut off by its token limit is set aside and the page read again in tiles",
       %{page: page} do
    cut_off =
      reading("<table><tr><td>Wake up, D, E, F", %{"truncated" => true, "new_tokens" => 8192})

    assert {_, {:ok, c}} = read("vol", page, cut_off)
    assert c.status == "superseded" and c.provenance["truncated"] == true

    p = Repo.get!(Page, page.id)
    assert p.status == "offered" and is_nil(p.leased_by) and is_nil(p.text)

    assert p.route["dense"] == true
    assert p.route["read"] == %{"mode" => "tiles", "max_side" => 1540, "max_new_tokens" => 8192}
    assert p.route["reason"] =~ "in tiles (too dense for one reading)"

    # the same volunteer (maybe the only one hosting the model) reads it again, in tiles
    tiles = reading("LIZA LEHMANN.\n\nCountry Courtship", %{"read" => %{"mode" => "tiles"}})
    assert {u, {:ok, done}} = read("vol", page, tiles)
    assert u.route["read"]["mode"] == "tiles"
    assert done.status == "accepted"

    assert %{status: "done", text: "LIZA LEHMANN.\n\nCountry Courtship"} =
             Repo.get!(Page, page.id)
  end

  test "in tiles, a cut-off reading is taken: there's no smaller way to read it", %{page: page} do
    Repo.update_all(Page, set: [route: PageRouter.dense(@route)])

    assert {_, {:ok, %{status: "accepted"}}} =
             read("vol", page, reading("a lot", %{"truncated" => true}))
  end

  test "a model that can't read tiles has its cut-off reading taken", %{page: page} do
    Repo.update_all(Page, set: [route: %{@route | "pipeline" => "browser-nemotron"}])
    cut_off = reading("a lot", %{"truncated" => true}, "browser-nemotron")
    assert {_, {:ok, %{status: "accepted"}}} = read("vol", page, cut_off)
    refute Repo.get!(Page, page.id).route["dense"]
  end

  test "a reading that finished is taken as ever", %{page: page} do
    assert {_, {:ok, %{status: "accepted"}}} =
             read("vol", page, reading("short", %{"new_tokens" => 12}))

    assert Repo.aggregate(Contribution, :count) == 1
  end

  describe "retile_cut_off/0, for pages finished before cut-off readings were noticed" do
    defp finished(page, pipeline, prov, route \\ @route) do
      page |> Ecto.Changeset.change(status: "done", text: "…", route: route) |> Repo.update!()

      Repo.insert!(%Contribution{
        page_id: page.id,
        worker: "vol",
        pipeline: pipeline,
        text: "…",
        status: "accepted",
        provenance: prov
      })
    end

    defp another(page, i) do
      Repo.insert!(%Page{
        item_id: page.item_id,
        canvas_index: i,
        image_service: "https://iiif.example.org/#{i}"
      })
    end

    test "a reading that used every token its read allowed is set aside, its page read again in tiles",
         %{page: page} do
      # the volunteer's read said 8192; LightOn 1B's own limit is 8192 too
      cut =
        finished(page, "browser-lighton3-1b", %{
          "new_tokens" => 8192,
          "read" => %{"max_new_tokens" => 8192}
        })

      by_default = finished(another(page, 1), "browser-lighton3-1b", %{"new_tokens" => 8192})

      said_so =
        finished(another(page, 2), "browser-chandra2", %{"truncated" => true, "new_tokens" => 10})

      chandra = finished(another(page, 3), "browser-chandra2", %{"new_tokens" => 4096})
      # left: it finished, Nemotron can't tile, and a page already in tiles
      short = finished(another(page, 4), "browser-lighton3-1b", %{"new_tokens" => 812})
      nemotron = finished(another(page, 5), "browser-nemotron", %{"new_tokens" => 8192})

      tiled =
        finished(
          another(page, 6),
          "browser-lighton3-1b",
          %{"new_tokens" => 4096, "read" => %{"max_new_tokens" => 4096}},
          PageRouter.dense(@route)
        )

      no_prov = finished(another(page, 7), "browser-lighton3-1b", nil)
      odd = finished(another(page, 8), "browser-lighton3-1b", %{"new_tokens" => "lots"})

      assert Volunteer.retile_cut_off() == 4

      for c <- [cut, by_default, said_so, chandra] do
        assert Repo.reload!(c).status == "superseded"
        p = Repo.get!(Page, c.page_id)
        assert p.status == "offered" and p.route["dense"] and p.route["read"]["mode"] == "tiles"
      end

      for c <- [short, nemotron, tiled, no_prov, odd] do
        assert Repo.reload!(c).status == "accepted"
        assert Repo.get!(Page, c.page_id).status == "done"
      end

      # and it's read again, in tiles
      assert {:ok, u} = Volunteer.lease("vol", browser_only: true)
      assert u.route["read"]["mode"] == "tiles"
      assert Volunteer.retile_cut_off() == 0
    end
  end

  test "a dense page stays dense when routed again" do
    dense =
      PageRouter.dense(Map.merge(@route, %{"scripts" => ["latin"], "layout" => "table_or_toc"}))

    again = PageRouter.redecide(dense, :volunteer, %{language: "English", metadata: %{}})
    assert again["dense"] and again["read"]["mode"] == "tiles"
    assert again["reason"] =~ ~r/in tiles \(too dense for one reading\)$/
    refute again["reason"] =~ ~r/one reading\).*one reading\)/
  end
end
