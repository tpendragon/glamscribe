defmodule GlamScribe.DiscoveryTest do
  @moduledoc """
  `items.text_changed_at` (kept by a trigger on pages) at each place page
  text is written, and the activity lists built on it.
  """
  use GlamScribe.DataCase, async: true

  import Ecto.Query
  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Discovery, Institutions, Library, Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  defp changed_at(id), do: Repo.get!(Item, id).text_changed_at
  defp created_at(id), do: Repo.get!(Item, id).text_created_at

  defp later?(a, b), do: DateTime.compare(a, b) == :gt

  defp result(text), do: %{text: text, pipeline: "auto", provenance: %{"runtime" => "test"}}

  defp page_at(item_id, index),
    do: Repo.get_by!(Page, item_id: item_id, canvas_index: index)

  # an item with page 0 done and page 1 offered to volunteers, routed
  defp half_read! do
    item = item!(pages: 2, done: 1, pipeline: "auto")
    Volunteer.offer_item(item.id)

    Repo.update_all(from(p in Page, where: p.item_id == ^item.id),
      set: [route: %{"pipeline" => "auto"}]
    )

    item
  end

  describe "text_changed_at" do
    test "is nil until a page is done, then set (first and last) when one is" do
      item = item!(pages: 2, done: 0)
      assert changed_at(item.id) == nil and created_at(item.id) == nil

      done = item!(pages: 2, done: 1)
      assert %DateTime{} = at = changed_at(done.id)
      assert created_at(done.id) == at
    end

    test "a lease, a release and other bookkeeping don't change it" do
      item = half_read!()
      before = changed_at(item.id)

      {:ok, u} = Volunteer.lease("alice", item_id: item.id)
      assert u.canvas_index == 1
      assert page_at(item.id, 1).leased_by == "alice"

      # an unread page's bookkeeping, and a done page's non-text fields
      Repo.update_all(from(p in Page, where: p.item_id == ^item.id and p.canvas_index == 1),
        set: [leased_by: nil, lease_expires_at: nil, status: "offered", error: "x"]
      )

      Repo.update_all(from(p in Page, where: p.item_id == ^item.id and p.canvas_index == 0),
        set: [
          stats: %{"a" => 1},
          route: %{"pipeline" => "other"},
          updated_at: ~N[2030-01-01 00:00:00]
        ]
      )

      assert changed_at(item.id) == before
    end

    test "an accepted volunteer reading changes it; the same text again doesn't" do
      item = half_read!()
      before = changed_at(item.id)

      {:ok, u} = Volunteer.lease("alice", item_id: item.id)
      {:ok, c} = Volunteer.submit("alice", u.page_id, result("New words"))
      assert c.status == "accepted"
      assert page_at(item.id, 1).text == "New words"

      after_accept = changed_at(item.id)
      assert later?(after_accept, before)
      assert created_at(item.id) == before

      # rewriting a done page with identical text and regions is no change
      page = page_at(item.id, 1)

      Repo.update_all(from(p in Page, where: p.id == ^page.id),
        set: [text: "New words", regions: page.regions, status: "done"]
      )

      assert changed_at(item.id) == after_accept

      # an admin's edit of a done page's text is
      page |> Ecto.Changeset.change(text: "Corrected words") |> Repo.update!()
      assert later?(changed_at(item.id), after_accept)

      # and of its regions
      at = changed_at(item.id)

      page_at(item.id, 1)
      |> Ecto.Changeset.change(regions: [%{"text" => "a region"}])
      |> Repo.update!()

      assert later?(changed_at(item.id), at)
    end

    test "a page routed to 'none' (done, empty) changes it" do
      item = item!(pages: 1, done: 0, pipeline: "auto")
      Volunteer.offer_item(item.id)
      {:ok, u} = Volunteer.lease("lab", item_id: item.id, pipelines: [], tasks: ["route"])
      assert u.task == "route"

      {:ok, %{"pipeline" => "none"}} =
        Volunteer.submit_route("lab", u.page_id, %{
          "scripts" => ["latin"],
          "material" => "printed",
          "layout" => "simple",
          "has_text" => false,
          "rotate" => 0
        })

      assert page_at(item.id, 0).status == "done"
      assert %DateTime{} = changed_at(item.id)
    end

    test "rolling back a volunteer's readings changes it, and the item stays listed as an Update" do
      item = half_read!()
      {:ok, u} = Volunteer.lease("mallory", item_id: item.id)
      {:ok, _} = Volunteer.submit("mallory", u.page_id, result("Vandalism"))
      read = changed_at(item.id)

      {:ok, %{pages: 1}} = Volunteer.rollback_worker("mallory")
      assert page_at(item.id, 1).status == "offered" and page_at(item.id, 1).text == nil
      assert later?(changed_at(item.id), read)

      assert [%{id: id, type: "Update"}] = Discovery.page(:all, 0)
      assert id == item.id
    end

    test "an item whose text is all rolled back is still listed (Update), not dropped" do
      item = item!(pages: 1, done: 0, pipeline: "auto")
      Volunteer.offer_item(item.id)
      Repo.update_all(Page, set: [route: %{"pipeline" => "auto"}])
      {:ok, u} = Volunteer.lease("mallory", item_id: item.id)
      {:ok, _} = Volunteer.submit("mallory", u.page_id, result("Vandalism"))
      assert [%{type: "Create"}] = Discovery.page(:all, 0)

      {:ok, _} = Volunteer.rollback_worker("mallory")
      assert Repo.get!(Item, item.id).pages_done == 0
      assert [%{type: "Update"}] = Discovery.page(:all, 0)
    end

    test "re-offering an item's done pages changes it" do
      item = item!(pages: 2, done: 2)
      before = changed_at(item.id)

      Volunteer.reoffer_item(item.id)
      assert page_at(item.id, 0).status == "offered"
      assert later?(changed_at(item.id), before)
    end

    test "offering an item's unread pages doesn't" do
      item = item!(pages: 2, done: 1)
      before = changed_at(item.id)
      Volunteer.offer_item(item.id)
      assert page_at(item.id, 1).status == "offered"
      assert changed_at(item.id) == before
    end

    test "deleting a done page changes it; a deleted item drops out of the list" do
      item = item!(pages: 2, done: 2)
      other = item!(pages: 1, done: 1)
      before = changed_at(item.id)

      Repo.delete!(page_at(item.id, 1))
      assert later?(changed_at(item.id), before)

      {:ok, _} = Library.delete_item(item.id)
      assert Enum.map(Discovery.page(:all, 0), & &1.id) == [other.id]
    end

    test "moving a done page to another item changes both" do
      a = item!(pages: 1, done: 1)
      b = item!(pages: 1, done: 0)
      before = changed_at(a.id)

      Repo.update_all(from(p in Page, where: p.item_id == ^a.id),
        set: [item_id: b.id, canvas_index: 1]
      )

      assert later?(changed_at(a.id), before)
      assert %DateTime{} = changed_at(b.id)
    end
  end

  describe "activity lists" do
    test "oldest first by text change, paged by position; gold items never" do
      [a, b, c] = for _ <- 1..3, do: item!(pages: 1, done: 1)
      item!(pages: 1, done: 1, status: "gold")
      item!(pages: 1, done: 0)

      # a changes again: it moves to the end
      page_at(a.id, 0) |> Ecto.Changeset.change(text: "again") |> Repo.update!()

      assert Discovery.count(:all) == 3

      assert Enum.map(Discovery.page(:all, 0, 2), &{&1.id, &1.type}) == [
               {b.id, "Create"},
               {c.id, "Create"}
             ]

      assert Enum.map(Discovery.page(:all, 1, 2), &{&1.id, &1.type}) == [{a.id, "Update"}]
      assert Discovery.page(:all, 2, 2) == []

      times = Enum.map(Discovery.page(:all, 0), & &1.end_time)
      assert times == Enum.sort(times, DateTime)
    end

    test "page counts: at least one page" do
      assert Discovery.page_count(0, 10) == 1
      assert Discovery.page_count(10, 10) == 1
      assert Discovery.page_count(11, 10) == 2
      assert Discovery.page_size() == 1000
    end

    test "per institution: only its items, and only once approved" do
      ours = Institutions.ensure_approved("example.org", "admin@example.org")
      pending = Institutions.ensure_requested("example.net")
      mine = item!(pages: 1, done: 1)
      theirs = item!(pages: 1, done: 1)
      Repo.update_all(from(i in Item, where: i.id == ^mine.id), set: [institution_id: ours.id])

      Repo.update_all(from(i in Item, where: i.id == ^theirs.id),
        set: [institution_id: pending.id]
      )

      assert Discovery.institution("Example.ORG").id == ours.id
      assert Discovery.institution("example.net") == nil
      assert Discovery.institution("example.com") == nil

      assert Discovery.count(ours) == 1
      assert [%{id: id}] = Discovery.page(ours, 0)
      assert id == mine.id
      assert Discovery.count(:all) == 2
    end
  end
end
