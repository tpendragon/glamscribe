defmodule OcrRunner.VolunteerLeaseCapTest do
  # M1: a worker holds a bounded number of live leases
  use OcrRunner.DataCase, async: true

  import Ecto.Query

  alias OcrRunner.{Repo, Volunteer}
  alias OcrRunner.Library.{Item, Page}

  setup do
    for n <- 1..4 do
      item =
        Repo.insert!(%Item{
          id: "cap-#{n}",
          label: "Book #{n}",
          manifest_url: "https://example.org/#{n}.json",
          pipeline: "auto"
        })

      for i <- 0..1 do
        Repo.insert!(%Page{
          item_id: item.id,
          canvas_index: i,
          image_service: "https://iiif.example.org/#{n}/#{i}"
        })
      end

      Volunteer.offer_item(item.id)
    end

    Repo.update_all(Page, set: [route: %{"pipeline" => "browser-lighton3-1b"}])
    :ok
  end

  defp held(worker),
    do:
      Repo.all(
        from p in Page,
          where: p.leased_by == ^worker and p.lease_expires_at > ^DateTime.utc_now(),
          select: p.id
      )

  test "the defaults: 2 live leases for browser-only tokens, 8 for trusted ones" do
    assert Volunteer.max_leases(true) == 2
    assert Volunteer.max_leases(false) == 8
  end

  test "leasing another item's page releases a browser token's oldest lease" do
    t0 = DateTime.utc_now()

    lease = fn item, s ->
      Volunteer.lease("tab", item_id: item, browser_only: true, now: DateTime.add(t0, s))
    end

    {:ok, a} = lease.("cap-1", 0)
    {:ok, b} = lease.("cap-2", 1)
    assert Enum.sort(held("tab")) == Enum.sort([a.page_id, b.page_id])

    # a third lease: the oldest (a) goes back to the queue
    {:ok, c} = lease.("cap-3", 2)
    assert Enum.sort(held("tab")) == Enum.sort([b.page_id, c.page_id])

    released = Repo.get!(Page, a.page_id)
    assert released.status == "offered"
    assert is_nil(released.leased_by) and is_nil(released.lease_expires_at)

    # and someone else can have it
    assert {:ok, %{page_id: id}} = Volunteer.lease("other", item_id: "cap-1", browser_only: true)
    assert id == a.page_id
  end

  test "renewing a held page doesn't count as another lease" do
    {:ok, a} = Volunteer.lease("tab", item_id: "cap-1", browser_only: true)
    {:ok, b} = Volunteer.lease("tab", item_id: "cap-2", browser_only: true)
    # leasing cap-1 again renews a (the first free-or-mine page there)
    {:ok, a2} = Volunteer.lease("tab", item_id: "cap-1", browser_only: true)
    assert a2.page_id == a.page_id
    assert Enum.sort(held("tab")) == Enum.sort([a.page_id, b.page_id])
  end

  test "trusted tokens may hold more" do
    ids =
      for n <- 1..4, do: elem(Volunteer.lease("cli", item_id: "cap-#{n}"), 1).page_id

    assert Enum.sort(held("cli")) == Enum.sort(ids)
  end

  test "route units count too, and a released gold page keeps its status" do
    gold = Repo.get_by!(Page, item_id: "cap-4", canvas_index: 1)
    gold |> Ecto.Changeset.change(gold_text: "Known", status: "gold") |> Repo.update!()
    Repo.update_all(from(p in Page, where: p.item_id in ["cap-2", "cap-3"]), set: [route: nil])

    t0 = DateTime.utc_now()
    at = &[browser_only: true, now: DateTime.add(t0, &1)]

    {:ok, g} = Volunteer.lease("tab", [gold: true, pipelines: ["browser-lighton3-1b"]] ++ at.(0))
    assert g.page_id == gold.id

    {:ok, r1} = Volunteer.lease("tab", [tasks: ["route"], item_id: "cap-2"] ++ at.(1))
    assert r1.task == "route"
    {:ok, r2} = Volunteer.lease("tab", [tasks: ["route"], item_id: "cap-3"] ++ at.(2))
    assert r2.task == "route" and r2.page_id != r1.page_id

    assert Enum.sort(held("tab")) == Enum.sort([r1.page_id, r2.page_id])
    assert %Page{status: "gold", leased_by: nil} = Repo.get!(Page, gold.id)
  end
end
