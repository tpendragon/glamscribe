defmodule OcrRunner.Volunteer do
  @moduledoc """
  Coordinator for distributed OCR: hands pages to remote workers
  (collaborators' machines today, browsers later) and collects results.

  The protocol is deliberately small:

    1. `lease/2` — a worker asks for work and gets one page (IIIF image
       service + catalog hints) that it hasn't already done. The lease
       expires after `lease_seconds`, so crashed workers don't strand pages.
    2. `submit/3` — the worker posts its text, regions and provenance.
    3. When a page has `replication` contributions it is settled:
       * 1 contribution (trusted collaborators): accepted as-is;
       * 2+: compared pairwise with CER; if they agree within
         `agree_cer` the page is accepted, otherwise it's marked
         `disputed` for a trusted re-run.

  Accepted text is written to the page like a local run (pipeline prefixed
  `volunteer:`), so the reader, exports and dataset all see it.
  """

  import Ecto.Query
  alias OcrRunner.{Repo, Library, Metrics}
  alias OcrRunner.Library.Page
  alias OcrRunner.Volunteer.Contribution

  # only pages explicitly offered to volunteers (`offer_item/2`); locally
  # queued pages belong to the Oban pipeline
  @workable ~w(offered leased)

  def config, do: Application.get_env(:ocr_runner, __MODULE__, [])
  def lease_seconds, do: Keyword.get(config(), :lease_seconds, 15 * 60)
  def agree_cer, do: Keyword.get(config(), :agree_cer, 0.05)
  @doc "Share of leases that are hidden gold pages (known answers), 0.0–1.0."
  def gold_rate, do: Keyword.get(config(), :gold_rate, 0.0)

  @doc "Map a bearer token to a worker name (authorized collaborators)."
  def worker_for_token(token) when is_binary(token) and token != "" do
    tokens = Keyword.get(config(), :tokens, %{})

    Enum.find_value(tokens, :error, fn {t, name} ->
      if Plug.Crypto.secure_compare(t, token), do: {:ok, name}
    end)
  end

  def worker_for_token(_), do: :error

  @doc """
  Lease the next page for `worker`. Options: `:item_id` to restrict to one
  item, `:now` (for tests). Returns `{:ok, unit}` or `:none`.
  """
  def lease(worker, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now()) |> DateTime.truncate(:second)

    gold? = Keyword.get_lazy(opts, :gold, fn -> :rand.uniform() < gold_rate() end)

    Repo.transaction(fn ->
      pick =
        (gold? && is_nil(opts[:item_id]) && next_gold(worker)) ||
          next_page(worker, now, opts[:item_id])

      case pick do
        nil ->
          :none

        page ->
          # gold pages keep their status; only the lease is recorded
          status = if page.gold_text, do: page.status, else: "leased"
          expires = DateTime.add(now, lease_seconds())

          {1, _} =
            from(p in Page, where: p.id == ^page.id)
            |> Repo.update_all(
              set: [
                status: status,
                leased_by: worker,
                lease_expires_at: expires,
                updated_at: NaiveDateTime.utc_now()
              ]
            )

          {:ok, unit(%{Repo.preload(page, :item) | lease_expires_at: expires, leased_by: worker})}
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, e} -> {:error, e}
    end
  end

  defp next_page(worker, now, item_id) do
    done_by_worker = from(c in Contribution, where: c.worker == ^worker, select: c.page_id)

    contribution_count =
      from(c in Contribution, where: c.page_id == parent_as(:page).id, select: count(c.id))

    from(p in Page,
      as: :page,
      where: p.status in @workable,
      where: p.id not in subquery(done_by_worker),
      # free, expired, or (re-)leased to this same worker
      where: is_nil(p.leased_by) or p.lease_expires_at < ^now or p.leased_by == ^worker,
      where: subquery(contribution_count) < p.replication,
      order_by: [asc: p.item_id, asc: p.canvas_index],
      limit: 1
    )
    |> maybe_item(item_id)
    |> Repo.one()
  end

  # a gold page this worker hasn't done yet (random, so order can't be learned)
  defp next_gold(worker) do
    done_by_worker = from(c in Contribution, where: c.worker == ^worker, select: c.page_id)

    from(p in Page,
      where: not is_nil(p.gold_text) and p.id not in subquery(done_by_worker),
      # pages currently in normal volunteer work are never used as gold
      where: p.status not in @workable,
      order_by: fragment("RANDOM()"),
      limit: 1
    )
    |> Repo.one()
  end

  defp maybe_item(q, nil), do: q
  defp maybe_item(q, id), do: where(q, [p], p.item_id == ^id)

  @doc "The work unit sent to a worker: everything needed to OCR the page."
  def unit(%Page{} = page) do
    hints = OcrRunner.Router.page_hints(page.item)

    %{
      page_id: page.id,
      item_id: page.item_id,
      canvas_index: page.canvas_index,
      canvas_id: page.canvas_id,
      image_service: page.image_service,
      width: page.width,
      height: page.height,
      expected_scripts: hints.expected_scripts,
      direction: hints.direction,
      pipeline: page.item.pipeline || "auto",
      lease_expires_at: page.lease_expires_at
    }
  end

  @doc """
  Record `worker`'s result for `page_id`. The worker must hold the lease
  (or the lease must have lapsed with nobody else holding it).
  Returns `{:ok, contribution}` or `{:error, reason}`.
  """
  def submit(worker, page_id, attrs, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    Repo.transaction(fn ->
      page = Repo.get(Page, page_id) || Repo.rollback(:not_found)

      cond do
        page.gold_text && page.leased_by == worker && page.status not in @workable ->
          score_gold(page, worker, attrs)

        page.leased_by != worker and
            not (is_nil(page.leased_by) or DateTime.compare(page.lease_expires_at, now) == :lt) ->
          Repo.rollback(:not_leased)

        page.status not in @workable ->
          Repo.rollback(:already_settled)

        true ->
          attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

          c =
            %Contribution{page_id: page.id, worker: worker}
            |> Contribution.changeset(attrs)
            |> Repo.insert()
            |> case do
              {:ok, c} -> c
              {:error, cs} -> Repo.rollback(cs)
            end

          from(p in Page, where: p.id == ^page.id)
          |> Repo.update_all(set: [leased_by: nil, lease_expires_at: nil])

          settle(Repo.reload!(page))
          Repo.reload!(c)
      end
    end)
    |> tap(fn
      {:ok, c} -> Library.refresh_item_status(Repo.get!(Page, c.page_id).item_id)
      _ -> :ok
    end)
  end

  # Score against the known text; never touches the page's own OCR.
  defp score_gold(page, worker, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    cer =
      case attrs["text"] do
        t when is_binary(t) -> Metrics.score(page.gold_text, t).cer
        _ -> nil
      end

    c =
      %Contribution{page_id: page.id, worker: worker}
      |> Contribution.changeset(Map.merge(attrs, %{"status" => "gold", "agreement_cer" => cer}))
      |> Repo.insert()
      |> case do
        {:ok, c} -> c
        {:error, cs} -> Repo.rollback(cs)
      end

    from(p in Page, where: p.id == ^page.id)
    |> Repo.update_all(set: [leased_by: nil, lease_expires_at: nil])

    c
  end

  @doc """
  Per-worker accuracy on hidden gold pages:
  `%{worker => %{gold_pages: n, mean_cer: x}}`. Use it to weight or
  re-check a worker's results (e.g. require replication above a threshold).
  """
  def worker_stats do
    from(c in Contribution,
      where: c.status == "gold" and not is_nil(c.agreement_cer),
      group_by: c.worker,
      select: {c.worker, %{gold_pages: count(c.id), mean_cer: avg(c.agreement_cer)}}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Create hidden gold pages from eval pages with ground truth. Reuses the
  real item/page when it's already in the library (so gold units look like
  any other page); otherwise creates a hidden item (status "gold").
  """
  def import_gold(eval_pages \\ OcrRunner.Evals.pages()) do
    for ep <- eval_pages, is_binary(ep[:ground_truth]) and ep.ground_truth != "", reduce: 0 do
      n ->
        item =
          Repo.get(OcrRunner.Library.Item, ep.manifest_id) ||
            Repo.insert!(%OcrRunner.Library.Item{
              id: ep.manifest_id,
              label: "gold",
              manifest_url: OcrRunner.IIIF.manifest_url(ep.manifest_id),
              status: "gold",
              route: gold_route(ep)
            })

        page =
          Repo.get_by(Page, item_id: item.id, canvas_index: ep.canvas_index) ||
            %Page{item_id: item.id, canvas_index: ep.canvas_index, status: "gold"}

        page
        |> Ecto.Changeset.change(
          gold_text: ep.ground_truth,
          image_service: page.image_service || ep.image_service,
          canvas_id: page.canvas_id || ep[:canvas_id],
          width: page.width || ep[:width],
          height: page.height || ep[:height]
        )
        |> Repo.insert_or_update!()

        n + 1
    end
  end

  defp gold_route(ep) do
    hints = OcrRunner.Evals.hints(ep.category)

    %{
      "expected_scripts" => Enum.map(hints[:expected_scripts] || [], &to_string/1),
      "direction" => to_string(hints[:direction] || "ltr")
    }
  end

  @doc false
  def settle(%Page{} = page) do
    cs = Repo.all(from c in Contribution, where: c.page_id == ^page.id, order_by: c.id)

    cond do
      length(cs) < page.replication ->
        page |> Ecto.Changeset.change(status: "offered") |> Repo.update!()

      length(cs) == 1 ->
        accept(page, hd(cs), [])

      true ->
        [first | rest] = cs
        cers = Enum.map(rest, &Metrics.score(first.text, &1.text).cer)
        worst = Enum.max(cers)

        if worst <= agree_cer() do
          accept(page, first, Enum.zip(rest, cers))
          first |> Ecto.Changeset.change(agreement_cer: worst) |> Repo.update!()
        else
          Enum.each(cs, &(&1 |> Ecto.Changeset.change(status: "disputed") |> Repo.update!()))

          page
          |> Ecto.Changeset.change(status: "disputed", error: "replicas disagree (cer #{worst})")
          |> Repo.update!()
        end
    end
  end

  defp accept(page, winner, others) do
    winner |> Ecto.Changeset.change(status: "accepted") |> Repo.update!()

    for {c, cer} <- others,
        do: c |> Ecto.Changeset.change(status: "accepted", agreement_cer: cer) |> Repo.update!()

    page
    |> Page.changeset(%{
      status: "done",
      pipeline: "volunteer:" <> (winner.pipeline || "unknown"),
      text: winner.text,
      regions: winner.regions,
      error: nil,
      stats:
        Map.merge(winner.provenance || %{}, %{
          "worker" => winner.worker,
          "contributions" => length(others) + 1
        })
    })
    |> Repo.update!()
  end

  @doc "Make pages of an item available to volunteers (`replication` copies each)."
  def offer_item(item_id, replication \\ 1) do
    from(p in Page, where: p.item_id == ^item_id and p.status not in ["done", "gold"])
    |> Repo.update_all(
      set: [status: "offered", replication: replication, leased_by: nil, lease_expires_at: nil]
    )
  end
end
