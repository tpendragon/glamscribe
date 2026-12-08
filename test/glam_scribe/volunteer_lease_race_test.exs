defmodule GlamScribe.VolunteerLeaseRaceTest do
  # M1: concurrent leases never get the same page. These run on real
  # connections outside the sandbox (committed rows, cleaned up after), so
  # the transactions really are concurrent; async: false keeps other tests
  # from seeing the rows.
  use GlamScribe.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Presence

  @item "race-item"
  @pages 12

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    pages =
      unboxed(fn ->
        Repo.insert!(%Item{
          id: @item,
          label: "Race",
          manifest_url: "https://example.org/race.json",
          pipeline: "auto",
          status: "processing"
        })

        for i <- 0..(@pages - 1) do
          Repo.insert!(%Page{
            item_id: @item,
            canvas_index: i,
            image_service: "https://iiif.example.org/race/#{i}",
            status: "offered",
            route: %{"pipeline" => "browser-lighton3-1b"}
          })
        end
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from p in Page, where: p.item_id == @item)
        Repo.delete_all(from i in Item, where: i.id == @item)
        Repo.delete_all(from w in Presence, where: like(w.worker, "racer-%"))
      end)
    end)

    %{pages: pages}
  end

  test "simultaneous leases all get different pages" do
    test = self()

    tasks =
      for n <- 1..10 do
        Task.async(fn ->
          send(test, {:ready, self()})
          receive do: (:go -> :ok)

          unboxed(fn ->
            Volunteer.lease("racer-#{n}", item_id: @item, browser_only: true)
          end)
        end)
      end

    # release them together
    pids =
      for _ <- tasks do
        assert_receive {:ready, pid}
        pid
      end

    Enum.each(pids, &send(&1, :go))

    ids = tasks |> Task.await_many(10_000) |> Enum.map(fn {:ok, u} -> u.page_id end)
    assert length(Enum.uniq(ids)) == 10

    holders =
      unboxed(fn -> Repo.all(from p in Page, where: p.id in ^ids, select: p.leased_by) end)

    assert Enum.sort(holders) == Enum.sort(for n <- 1..10, do: "racer-#{n}")
  end

  # deterministic: a page row locked by another transaction (a lease in
  # flight) is skipped, not read as free and not waited for
  defp holding_lock(page_id, fun) do
    test = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.one!(from p in Page, where: p.id == ^page_id, lock: "FOR UPDATE")
            send(test, :locked)
            receive do: (:release -> :ok)
          end)
        end)
      end)

    assert_receive :locked

    try do
      fun.()
    after
      send(holder.pid, :release)
      Task.await(holder)
    end
  end

  test "a reading lease skips a page another lease has locked", %{pages: [first, second | _]} do
    {:ok, u} =
      holding_lock(first.id, fn ->
        unboxed(fn -> Volunteer.lease("racer-a", item_id: @item, browser_only: true) end)
      end)

    assert u.page_id == second.id
  end

  test "so does a route lease", %{pages: [first, second | _]} do
    unboxed(fn ->
      Repo.update_all(from(p in Page, where: p.item_id == @item), set: [route: nil])
    end)

    {:ok, u} =
      holding_lock(first.id, fn ->
        unboxed(fn ->
          Volunteer.lease("racer-r", tasks: ["route"], item_id: @item, browser_only: true)
        end)
      end)

    assert u.task == "route"
    assert u.page_id == second.id
  end
end
