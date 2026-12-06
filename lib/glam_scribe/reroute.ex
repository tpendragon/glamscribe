defmodule GlamScribe.Reroute do
  @moduledoc """
  Route again the pages a volunteer's sorter has sorted that are still
  waiting for a reader, from what the sorter stored on the route
  (`GlamScribe.PageRouter.redecide/3`), without sorting them again.

  A route is fixed when a page is sorted, read settings included, so a
  changed approval (`GlamScribe.RoutingPolicy.approve/3`) or a changed
  routing table in a deploy would otherwise only reach pages sorted after
  it: a book sorted the day before English print was approved with the
  grounding prompt was read without it. An approval reroutes on its own
  (`after_approval/0`); after a deploy that changes the table, run `all/1`.

  Left alone: a page being read (a live lease), one with a reading already
  (its next reading must be by the same model), one whose pipeline was
  chosen by hand for the item, a gold page, and one with no text to read.
  """

  import Ecto.Query
  require Logger

  alias GlamScribe.{PageRouter, Repo}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Contribution

  @doc """
  Route again `item`'s waiting pages (in the caller's transaction, if any).
  Returns how many routes changed.
  """
  def item(%Item{} = item, now \\ DateTime.utc_now()) do
    catalog = %{language: item.route["language"], metadata: item.metadata}

    from(p in waiting(now), where: p.item_id == ^item.id, lock: "FOR UPDATE SKIP LOCKED")
    |> Repo.all()
    |> Enum.reject(&(&1.route["routed_by"] == "operator" or &1.route["pipeline"] == "none"))
    |> Enum.count(fn page ->
      route = PageRouter.redecide(page.route, :volunteer, catalog)

      if route != page.route do
        page |> Ecto.Changeset.change(route: route) |> Repo.update!()
      end
    end)
  end

  @doc """
  Route again every item's waiting pages, an item at a time. Returns how
  many routes changed.
  """
  def all(now \\ DateTime.utc_now()) do
    ids = Repo.all(from(p in waiting(now), distinct: true, select: p.item_id))

    n =
      ids
      |> Enum.map(fn id ->
        {:ok, n} = Repo.transaction(fn -> item(Repo.get!(Item, id), now) end)
        n
      end)
      |> Enum.sum()

    Logger.info("rerouted #{n} waiting pages in #{length(ids)} items")
    n
  end

  @doc """
  `all/1` after an approval: in the background, or at once when
  `:reroute_after_approval` is `:sync` (tests, so it ends with them).
  """
  def after_approval do
    if Application.get_env(:glam_scribe, :reroute_after_approval) == :sync,
      do: {:ok, all()},
      else: Task.Supervisor.start_child(GlamScribe.TaskSupervisor, fn -> all() end)
  end

  # sorted, offered, not being read and with no reading
  defp waiting(now) do
    read = from(c in Contribution, where: c.status != "superseded", select: c.page_id)

    from(p in Page,
      where:
        p.status == "offered" and is_nil(p.gold_text) and not is_nil(p.route) and
          fragment("? <> 'null'::jsonb", p.route) and
          (is_nil(p.leased_by) or p.lease_expires_at < ^now) and
          p.id not in subquery(read)
    )
  end
end
