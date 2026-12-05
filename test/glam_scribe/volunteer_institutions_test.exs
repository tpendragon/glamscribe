defmodule GlamScribe.VolunteerInstitutionsTest do
  @moduledoc """
  A volunteer's institution preference: leasing (reading and sorting) and
  demand only cover the chosen institutions' items, still in queue order;
  no preference is everything, as before.
  """
  use GlamScribe.DataCase, async: true

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Institutions, Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  setup do
    princeton = Institutions.get_by_domain("princeton.edu")
    yale = Institutions.ensure_approved("yale.edu", "admin")
    pending = Institutions.ensure_requested("pending.edu")

    # queue order is by item id: "a-…" (Princeton) before "b-…" (Yale)
    p = item!(id: "a-princeton", pages: 2, pipeline: "auto") |> owned_by(princeton)
    y = item!(id: "b-yale", pages: 2, pipeline: "auto") |> owned_by(yale)
    Volunteer.offer_item(p.id)
    Volunteer.offer_item(y.id)

    %{princeton: princeton, yale: yale, pending: pending, p: p, y: y}
  end

  defp owned_by(%Item{} = item, inst) do
    Repo.update_all(from(i in Item, where: i.id == ^item.id), set: [institution_id: inst.id])
    item
  end

  defp route_all(pipeline \\ "glm"),
    do: Repo.update_all(Page, set: [route: %{"pipeline" => pipeline, "reason" => "test"}])

  defp lease(worker, opts), do: Volunteer.lease(worker, Keyword.put_new(opts, :gold, false))

  describe "reading work" do
    setup do
      route_all()
      :ok
    end

    test "no preference: queue order across institutions" do
      assert {:ok, %{item_id: "a-princeton"}} = lease("w1", institutions: nil)
      assert {:ok, %{item_id: "a-princeton"}} = lease("w2", institutions: [])
    end

    test "only the chosen institutions, in queue order" do
      assert {:ok, %{item_id: "b-yale", canvas_index: 0}} =
               lease("w1", institutions: ["yale.edu"])

      assert {:ok, %{item_id: "b-yale", canvas_index: 1}} =
               lease("w2", institutions: ["yale.edu"])

      assert {:ok, %{item_id: "a-princeton"}} =
               lease("w3", institutions: ["yale.edu", "princeton.edu"])
    end

    test "only X and nothing of X waiting: no work, even with others' pages open", %{y: y} do
      Repo.update_all(from(p in Page, where: p.item_id == ^y.id), set: [status: "done"])
      assert lease("w1", institutions: ["yale.edu"]) == :none
      # a preference naming none of ours (unknown, or not approved) is no work too
      assert lease("w1", institutions: ["unknown.edu"]) == :none
      assert lease("w1", institutions: ["pending.edu"]) == :none
      # while anyone else still gets Princeton's pages
      assert {:ok, %{item_id: "a-princeton"}} = lease("w2", [])
    end

    test "leased pages aren't handed out twice" do
      {:ok, a} = lease("w1", institutions: ["yale.edu"])
      {:ok, b} = lease("w2", institutions: ["yale.edu"])
      assert a.page_id != b.page_id
      # Yale's two pages are taken: the third reader gets nothing
      assert lease("w3", institutions: ["yale.edu"]) == :none
    end

    test "gold (hidden test) pages are served whatever the preference" do
      Repo.insert!(%Item{
        id: "gold-holder",
        manifest_url: "https://figgy.princeton.edu/m",
        status: "gold"
      })

      Repo.insert!(%Page{
        item_id: "gold-holder",
        canvas_index: 0,
        status: "gold",
        gold_text: "known",
        route: %{"pipeline" => "glm"}
      })

      assert {:ok, %{item_id: "gold-holder"}} =
               Volunteer.lease("tester", institutions: ["unknown.edu"], gold: true)
    end
  end

  describe "hosts a worker can't reach" do
    setup %{y: y} do
      Repo.update_all(from(p in Page, where: p.item_id == ^y.id),
        set: [image_service: "https://images.yale.edu/iiif/x"]
      )

      :ok
    end

    test "it gets other pages meanwhile, not the one it gave up on" do
      route_all()
      assert {:ok, %{item_id: "a-princeton", page_id: gave_up}} = lease("w1", [])

      # Princeton's books (its institution's domain), whichever host serves them
      assert {:ok, %{item_id: "b-yale"}} = lease("w1", avoid_hosts: ["figgy.princeton.edu"])

      # pages served from the host, whoever's books they are
      assert {:ok, %{item_id: "b-yale", page_id: other}} =
               lease("w2", avoid_hosts: ["iiif.example.org"])

      refute other == gave_up
      assert lease("w3", avoid_hosts: ["iiif.example.org", "images.yale.edu"]) == :none
      assert {:ok, %{item_id: "a-princeton"}} = lease("w4", avoid_hosts: [])
    end

    test "sorting too" do
      assert {:ok, %{task: "route", item_id: "b-yale"}} =
               lease("s1", tasks: ["route"], avoid_hosts: ["iiif.example.org"])

      assert {:ok, %{task: "route", item_id: "b-yale"}} =
               lease("s2", tasks: ["route"], avoid_hosts: ["www.princeton.edu", "nowhere"])
    end
  end

  describe "sorting work (route tasks)" do
    test "respects the preference" do
      assert {:ok, %{task: "route", item_id: "b-yale"}} =
               lease("s1", tasks: ["route"], institutions: ["yale.edu"])

      assert {:ok, %{task: "route", item_id: "a-princeton"}} = lease("s2", tasks: ["route"])
      assert lease("s3", tasks: ["route"], institutions: ["nowhere.edu"]) == :none
    end

    test "unrouted gold pages are still sorted under a preference" do
      Repo.update_all(Page, set: [status: "done"])

      Repo.insert!(%Item{
        id: "gold-holder",
        manifest_url: "https://figgy.princeton.edu/m",
        status: "gold"
      })

      Repo.insert!(%Page{
        item_id: "gold-holder",
        canvas_index: 0,
        status: "gold",
        gold_text: "known"
      })

      assert {:ok, %{task: "route", item_id: "gold-holder"}} =
               lease("s1", tasks: ["route"], institutions: ["yale.edu"])
    end
  end

  describe "demand" do
    test "counts only the chosen institutions' pages" do
      Repo.update_all(from(p in Page, where: p.item_id == "a-princeton"),
        set: [route: %{"pipeline" => "glm", "reason" => "x"}]
      )

      all = Volunteer.demand()
      assert all.to_route == 2
      assert [%{pipeline: "glm", waiting: 2}] = all.pipelines

      yale = Volunteer.demand(DateTime.utc_now(), institutions: ["yale.edu"])
      assert yale.to_route == 2
      assert yale.pipelines == []

      princeton = Volunteer.demand(DateTime.utc_now(), institutions: ["princeton.edu"])
      assert princeton.to_route == 0
      assert [%{pipeline: "glm", waiting: 2}] = princeton.pipelines

      none = Volunteer.demand(DateTime.utc_now(), institutions: ["unknown.edu"])
      assert none.to_route == 0 and none.pipelines == []
    end

    test "the contribute summary lists institutions with waiting pages", %{princeton: p, yale: y} do
      assert [%{domain: d1, waiting: 2}, %{domain: d2, waiting: 2}] =
               Volunteer.summary().institutions

      assert Enum.sort([d1, d2]) == Enum.sort([p.domain, y.domain])
    end
  end
end
