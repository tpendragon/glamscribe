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
  alias OcrRunner.Volunteer.{Account, Contribution, Presence}

  @topic "volunteer:activity"

  # no route: SQL NULL, or a JSON null written into the jsonb column
  defmacrop unrouted(route) do
    quote do: fragment("(? IS NULL OR ? = 'null'::jsonb)", unquote(route), unquote(route))
  end

  defmacrop route_field(route, key) do
    quote do: fragment("?->>?", unquote(route), unquote(key))
  end

  # only pages explicitly offered to volunteers (`offer_item/2`); locally
  # queued pages belong to the Oban pipeline
  @workable ~w(offered leased)

  def config, do: Application.get_env(:ocr_runner, __MODULE__, [])
  def lease_seconds, do: Keyword.get(config(), :lease_seconds, 15 * 60)
  def agree_cer, do: Keyword.get(config(), :agree_cer, 0.05)
  @doc "Share of leases that are hidden gold pages (known answers), 0.0–1.0."
  def gold_rate, do: Keyword.get(config(), :gold_rate, 0.0)

  @doc """
  Whether anyone may self-register (`register/1`). `:open` for public
  volunteering, `:closed` (default) when only configured tokens may work.
  """
  def registration, do: Keyword.get(config(), :registration, :closed)

  @doc """
  Map a bearer token to a worker name: configured collaborator tokens
  (`OCR_VOLUNTEER_TOKENS`) first, then volunteer accounts.
  """
  def worker_for_token(token) do
    case authenticate(token) do
      {:ok, %{name: name}} -> {:ok, name}
      :error -> :error
    end
  end

  @doc """
  Who a bearer token belongs to and what it may do:
  `{:ok, %{name: name, cli?: boolean}}` or `:error`. `cli?` tokens may
  lease pages for pipelines that don't run in a browser (the command-line
  worker's): operator-configured tokens (`OCR_VOLUNTEER_TOKENS`) and
  admin-issued accounts. Self-registered tokens are browser-only.
  """
  def authenticate(token) when is_binary(token) and token != "" do
    tokens = Keyword.get(config(), :tokens, %{})

    configured =
      Enum.find_value(tokens, fn {t, name} ->
        if Plug.Crypto.secure_compare(t, token), do: {:ok, %{name: name, cli?: true}}
      end)

    configured ||
      case Repo.get_by(Account, token_hash: Account.hash(token)) do
        %Account{name: name, admin_issued: cli?} -> {:ok, %{name: name, cli?: cli?}}
        nil -> :error
      end
  end

  def authenticate(_), do: :error

  @doc """
  Self-register a volunteer (a browser-only token). Returns
  `{:ok, account, token}`; the token is only ever available here. Names
  used by configured tokens are reserved.
  """
  def register(name), do: create_account(name, %Account{})

  @doc """
  An admin issues a command-line worker token (`admin_issued`: may lease
  pages for non-browser pipelines). `issued_by` is the admin's email.
  Returns `{:ok, account, token}`; the token is only ever available here.
  """
  def issue_cli_token(name, issued_by) when is_binary(issued_by),
    do: create_account(name, %Account{admin_issued: true, issued_by: issued_by})

  @doc "Admin-issued (command-line worker) accounts, newest first."
  def list_cli_accounts do
    Repo.all(from a in Account, where: a.admin_issued, order_by: [desc: a.id])
  end

  @doc "Revoke an admin-issued token (deletes the account; its readings stay)."
  def revoke_cli_token(id) do
    case Repo.get_by(Account, id: id, admin_issued: true) do
      %Account{} = a -> Repo.delete(a)
      nil -> {:error, :not_found}
    end
  end

  defp create_account(name, %Account{} = account) do
    token = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    reserved = config() |> Keyword.get(:tokens, %{}) |> Map.values()

    %{account | token_hash: Account.hash(token)}
    |> Account.changeset(%{name: name})
    |> Ecto.Changeset.validate_exclusion(:name, reserved, message: "is taken")
    |> Repo.insert()
    |> case do
      {:ok, account} -> {:ok, account, token}
      error -> error
    end
  end

  @doc "Subscribe to `{:contribution, event}` messages for every non-gold submission."
  def subscribe, do: Phoenix.PubSub.subscribe(OcrRunner.PubSub, @topic)

  # Gold (hidden test) pages never appear in the public feed, or workers
  # could learn which pages are tests.
  defp broadcast(%Contribution{status: "gold"}), do: :ok

  defp broadcast(%Contribution{} = c) do
    c = Repo.preload(c, page: :item)
    Phoenix.PubSub.broadcast(OcrRunner.PubSub, @topic, {:contribution, event(c)})
  end

  @doc "Public view of a contribution (for the activity feed)."
  def event(%Contribution{page: %Page{item: item} = page} = c) do
    %{
      id: c.id,
      worker: c.worker,
      status: c.status,
      pipeline: c.pipeline,
      page_id: page.id,
      item_id: page.item_id,
      label: item.label,
      canvas_index: page.canvas_index,
      image_service: page.image_service,
      chars: String.length(c.text || ""),
      elapsed_ms: get_in(c.provenance || %{}, ["elapsed_ms"]),
      at: c.inserted_at
    }
  end

  @doc """
  Everything the public contribute page shows: totals, a leaderboard
  (accepted pages and hidden-test accuracy per worker), recent activity
  (excluding gold and rejected readings) and the items currently open to volunteers.
  """
  def summary(opts \\ []) do
    recent_n = Keyword.get(opts, :recent, 20)

    accepted =
      from(c in Contribution,
        where: c.status == "accepted",
        group_by: c.worker,
        select: {c.worker, %{pages: count(c.id), last_at: max(c.inserted_at)}}
      )
      |> Repo.all()
      |> Map.new()

    gold = worker_stats()

    leaderboard =
      (Map.keys(accepted) ++ Map.keys(gold))
      |> Enum.uniq()
      |> Enum.map(fn w ->
        a = Map.get(accepted, w, %{pages: 0, last_at: nil})
        g = Map.get(gold, w, %{gold_pages: 0, mean_cer: nil})
        Map.merge(%{worker: w}, Map.merge(a, g))
      end)
      |> Enum.sort_by(&{-&1.pages, -&1.gold_pages, &1.worker})

    recent =
      from(c in Contribution,
        where: c.status not in ["gold", "rejected", "superseded"],
        order_by: [desc: c.id],
        limit: ^recent_n,
        preload: [page: :item]
      )
      |> Repo.all()
      |> Enum.map(&event/1)

    open_items =
      from(p in Page,
        join: i in assoc(p, :item),
        where: p.status in @workable or like(p.pipeline, "volunteer:%"),
        group_by: [i.id, i.label],
        select: %{
          id: i.id,
          label: i.label,
          open: sum(fragment("CASE WHEN ? IN ('offered','leased') THEN 1 ELSE 0 END", p.status)),
          done: sum(fragment("CASE WHEN ? = 'done' THEN 1 ELSE 0 END", p.status))
        },
        order_by: i.label
      )
      |> Repo.all()

    %{
      pages_done:
        Repo.one(from p in Page, where: like(p.pipeline, "volunteer:%"), select: count()),
      pages_open: Repo.one(from p in Page, where: p.status in @workable, select: count()),
      demand: demand(),
      volunteers: length(leaderboard),
      leaderboard: leaderboard,
      recent: recent,
      open_items: open_items
    }
  end

  @doc """
  Lease the next unit of work for `worker`. Every unit has a `task`:

    * `"route"` — run the page picker (the 10 MB router ONNX) on the page and
      submit its classification with `submit_route/4`. The coordinator never
      runs a model; it only applies the routing table to what it's sent.
    * `"ocr"` — read the page with the pipeline its route names (`route`).
      A page is only ever leased to a worker hosting that exact pipeline;
      if nobody does, it waits in the queue (`demand/0` reports it).

  Options:

    * `:pipelines` — the routed pipelines this worker hosts, by canonical
      name (e.g. `["chandra-page", "lighton4b"]`, or a browser's
      `["browser-lighton3-1b"]`). `nil` (trusted callers and tests only) means
      "anything, routed or not".
    * `:tasks` — what the worker accepts, default `["ocr"]`; `["route", "ocr"]`
      to also sort pages when there's no reading work for it.
    * `:browser_only` — the worker's token is browser-only (self-registered):
      reading work is limited to `OcrRunner.Models.browser_pipelines/0`,
      whatever it claims to host. Default `false` (trusted callers).
    * `:scripts` — writing systems the worker reads; only items whose catalog
      hints fit.
    * `:item_id`, `:gold` (force/skip a hidden test page), `:now` (tests).

  Every call also records the worker's presence (what it hosts, when it was
  last seen). Returns `{:ok, unit}` or `:none`.
  """
  def lease(worker, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now()) |> DateTime.truncate(:second)
    tasks = Keyword.get(opts, :tasks, ["ocr"])
    pipelines = opts[:pipelines] |> leasable(Keyword.get(opts, :browser_only, false))
    record_presence(worker, pipelines, tasks, now)

    gold? = Keyword.get_lazy(opts, :gold, fn -> :rand.uniform() < gold_rate() end)

    Repo.transaction(fn ->
      pick =
        cond do
          "ocr" not in tasks ->
            nil

          page = gold? && is_nil(opts[:item_id]) && next_gold(worker, pipelines) ->
            {"ocr", page}

          page = next_page(worker, now, opts[:item_id], opts[:scripts], pipelines) ->
            {"ocr", page}

          true ->
            nil
        end ||
          if "route" in tasks do
            if page = next_unrouted(worker, now, opts[:item_id]), do: {"route", page}
          end

      case pick do
        nil ->
          :none

        {task, page} ->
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

          page = %{Repo.preload(page, :item) | lease_expires_at: expires, leased_by: worker}
          {:ok, unit(page, task)}
      end
    end)
    # nothing in the transaction rolls back; failures raise
    |> then(fn {:ok, result} -> result end)
  end

  # a browser-only token only ever gets browser pipelines' pages
  defp leasable(pipelines, false), do: pipelines
  defp leasable(nil, true), do: OcrRunner.Models.browser_pipelines()

  defp leasable(pipelines, true),
    do: Enum.filter(pipelines, &(&1 in OcrRunner.Models.browser_pipelines()))

  defp record_presence(worker, pipelines, tasks, now) do
    Repo.insert!(
      %Presence{worker: worker, pipelines: pipelines || ["*"], tasks: tasks, seen_at: now},
      on_conflict: {:replace, [:pipelines, :tasks, :seen_at]},
      conflict_target: :worker
    )
  end

  defp free_or_mine(q, worker, now) do
    # free, expired, or (re-)leased to this same worker
    where(q, [p], is_nil(p.leased_by) or p.lease_expires_at < ^now or p.leased_by == ^worker)
  end

  # pages this worker has read (a superseded reading, from before the page
  # was re-run, doesn't stop them reading it again; a rejected one does)
  defp done_by(worker),
    do:
      from(c in Contribution,
        where: c.worker == ^worker and c.status != "superseded",
        select: c.page_id
      )

  defp next_page(worker, now, item_id, scripts, pipelines) do
    # rejected readings don't count toward a page's replication
    contribution_count =
      from(c in Contribution,
        where: c.page_id == parent_as(:page).id and c.status not in ["rejected", "superseded"],
        select: count(c.id)
      )

    from(p in Page,
      as: :page,
      where: p.status in @workable,
      where: p.id not in subquery(done_by(worker)),
      where: subquery(contribution_count) < p.replication,
      order_by: [asc: p.item_id, asc: p.canvas_index],
      limit: 1
    )
    |> free_or_mine(worker, now)
    |> hosted(pipelines)
    |> maybe_item(item_id)
    |> maybe_scripts(scripts)
    |> Repo.one()
  end

  # only pages routed to a pipeline this worker hosts (nil: anything)
  defp hosted(q, nil), do: q

  defp hosted(q, pipelines) when is_list(pipelines) do
    where(q, [p], route_field(p.route, "pipeline") in ^pipelines)
  end

  # A page nobody has routed yet: open volunteer work on an item that uses
  # the router (pipeline auto/auto-accurate), or a gold page, so test pages
  # get routed like everything else and their units look the same.
  defp next_unrouted(worker, now, item_id) do
    from(p in Page,
      join: i in assoc(p, :item),
      where: unrouted(p.route),
      where:
        (p.status in @workable and
           (is_nil(i.pipeline) or i.pipeline in ["auto", "auto-accurate"])) or
          (not is_nil(p.gold_text) and p.status not in @workable),
      order_by: [asc: p.item_id, asc: p.canvas_index],
      limit: 1
    )
    |> free_or_mine(worker, now)
    |> maybe_item(item_id)
    |> Repo.one()
  end

  defp maybe_scripts(q, nil), do: q

  defp maybe_scripts(q, scripts) do
    accepted = scripts |> OcrRunner.Scripts.parse() |> Enum.map(&to_string/1)

    # every expected script of the item must be one the worker reads (an
    # item without an expected_scripts list matches anyone)
    from p in q,
      join: i in assoc(p, :item),
      where:
        fragment(
          "(jsonb_typeof(?->'expected_scripts') IS DISTINCT FROM 'array' OR to_jsonb(?::text[]) @> (?->'expected_scripts'))",
          i.route,
          ^accepted,
          i.route
        )
  end

  # A gold page this worker hasn't done yet (random, so order can't be
  # learned), routed to a pipeline it hosts, so a gold unit always looks
  # like the work that worker normally gets.
  defp next_gold(worker, pipelines) do
    from(p in Page,
      where: not is_nil(p.gold_text) and p.id not in subquery(done_by(worker)),
      # pages currently in normal volunteer work are never used as gold
      where: p.status not in @workable,
      order_by: fragment("random()"),
      limit: 1
    )
    |> hosted(pipelines)
    |> Repo.one()
  end

  defp maybe_item(q, nil), do: q
  defp maybe_item(q, id), do: where(q, [p], p.item_id == ^id)

  @doc "The work unit sent to a worker: everything needed to route or OCR the page."
  def unit(%Page{} = page, task) do
    hints = OcrRunner.Router.page_hints(page.item)

    %{
      task: task,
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
      route: if(task == "ocr", do: public_route(page.route)),
      lease_expires_at: page.lease_expires_at
    }
  end

  # what an OCR worker needs from the stored route (not who routed it)
  defp public_route(nil), do: nil
  defp public_route(route), do: Map.drop(route, ["routed_by"])

  @router_keys ~w(scripts material material_p layout has_text rotate rotate_source table_kind)

  @doc """
  What's waiting and who could do it: `to_route` (pages nobody has sorted
  yet; any worker that accepts "route" tasks can), and per routed pipeline
  the number of `waiting` pages and of `hosts` online (workers seen within
  a lease period that host it), whether it runs in a `browser`, and the
  `reasons` the router gave (`[%{reason, pages}]`, e.g. "Chinese table of
  contents"). A pipeline with waiting pages and no hosts is work nobody is
  running right now. Browsers use this to decide which model, if any, is
  worth loading.
  """
  def demand(now \\ DateTime.utc_now()) do
    to_route =
      Repo.one(
        from p in Page, where: p.status in @workable and unrouted(p.route), select: count()
      )

    # pages waiting per pipeline, and why the router sent them there
    by_reason =
      from(p in Page,
        where: p.status in @workable and not unrouted(p.route),
        group_by: [route_field(p.route, "pipeline"), route_field(p.route, "reason")],
        select: {route_field(p.route, "pipeline"), route_field(p.route, "reason"), count()}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0), fn {_, reason, n} ->
        %{reason: reason || "unspecified", pages: n}
      end)

    since = DateTime.add(now, -lease_seconds()) |> DateTime.truncate(:second)
    online = Repo.all(from w in Presence, where: w.seen_at >= ^since)

    hosts = fn pipeline ->
      Enum.count(
        online,
        &("ocr" in &1.tasks and (pipeline in &1.pipelines or "*" in &1.pipelines))
      )
    end

    %{
      to_route: to_route,
      sorters: Enum.count(online, &("route" in &1.tasks)),
      pipelines:
        by_reason
        |> Enum.map(fn {p, reasons} ->
          %{
            pipeline: p,
            waiting: reasons |> Enum.map(& &1.pages) |> Enum.sum(),
            hosts: hosts.(p),
            browser: p in OcrRunner.Models.browser_pipelines(),
            reasons: Enum.sort_by(reasons, &{-&1.pages, &1.reason})
          }
        end)
        |> Enum.sort_by(&{-&1.waiting, &1.pipeline})
    }
  end

  @doc """
  `demand/1` as the public (and browser-only tokens) may see it: only the
  browser pipelines' rows, plus `non_browser_waiting`, the number of pages
  waiting for a model that can't run in a browser yet (no names).
  """
  def public_demand(%{pipelines: rows} = demand) do
    {browser, other} = Enum.split_with(rows, & &1.browser)

    other_waiting =
      other |> Enum.reject(&(&1.pipeline == "none")) |> Enum.map(& &1.waiting) |> Enum.sum()

    demand |> Map.put(:pipelines, browser) |> Map.put(:non_browser_waiting, other_waiting)
  end

  @doc """
  Route a page from the raw outputs of the models a volunteer ran
  (`OcrRunner.RawClassification`): the coordinator makes every decision, so
  workers only run models. Invalid input is `{:error, :invalid_classification}`.
  """
  def submit_route_raw(worker, page_id, raw, opts \\ []) do
    with {:ok, c} <- OcrRunner.RawClassification.classify(raw) do
      submit_route(worker, page_id, Map.put(c, "input", "raw"), opts)
    end
  end

  @doc """
  Record a volunteer's page-picker result for `page_id` (a `"route"` unit).
  `classification` is the router's output (`scripts`, `material`, `layout`,
  `has_text`, `rotate`, …). The coordinator applies the routing table
  (`OcrRunner.PageRouter.decide/3`, a lookup, not a model) with the item's
  catalog hints (the `:volunteer` table: most accurate, or a fast browser
  model where evals show it's as good) and stores the route; the page
  then goes only to workers hosting that pipeline. Older workers send this; current ones send raw
  model outputs (`submit_route_raw/4`). Returns `{:ok, route}` or
  `{:error, reason}`.
  """
  def submit_route(worker, page_id, classification, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    Repo.transaction(fn ->
      page = Repo.get(Page, page_id) || Repo.rollback(:not_found)
      page = Repo.preload(page, :item)

      cond do
        not is_nil(page.route) ->
          Repo.rollback(:already_routed)

        page.leased_by != worker and
            not (is_nil(page.leased_by) or DateTime.compare(page.lease_expires_at, now) == :lt) ->
          Repo.rollback(:not_leased)

        not is_map(classification) or not is_list(classification["scripts"]) ->
          Repo.rollback(:invalid_classification)

        true ->
          hints = OcrRunner.Router.page_hints(page.item)
          # the most accurate pick, or a fast browser model where our evals
          # show it's about as accurate (PageRouter.choose/2, :volunteer)
          # the catalog record: language, and (for Greek) title and date
          catalog = %{
            language: (page.item.route || %{})["language"],
            metadata: page.item.metadata
          }

          route =
            classification
            |> Map.take(@router_keys)
            |> OcrRunner.PageRouter.decide(hints.expected_scripts, :volunteer, catalog)
            |> OcrRunner.Evals.json_safe()
            |> Map.new(fn {k, v} -> {to_string(k), v} end)
            |> Map.put("routed_by", worker)
            # raw model outputs (decided here) or a worker-made classification
            |> Map.put("input", classification["input"] || "classification")

          # "none" (no text on the page) needs no reader: the page is done
          finish =
            cond do
              page.gold_text ->
                [status: page.status]

              route["pipeline"] == "none" ->
                [status: "done", text: "", pipeline: "volunteer:none"]

              true ->
                [status: "offered"]
            end

          from(p in Page, where: p.id == ^page.id)
          |> Repo.update_all(
            set:
              finish ++
                [
                  route: route,
                  leased_by: nil,
                  lease_expires_at: nil,
                  updated_at: NaiveDateTime.utc_now()
                ]
          )

          route
      end
    end)
    |> tap(fn
      {:ok, %{"pipeline" => "none"}} ->
        Library.refresh_item_status(Repo.get!(Page, page_id).item_id)

      _ ->
        :ok
    end)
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
          attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end) |> clean()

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
      {:ok, c} ->
        Library.refresh_item_status(Repo.get!(Page, c.page_id).item_id)
        broadcast(c)

      _ ->
        :ok
    end)
  end

  @doc """
  Server-side cleanup of a submission (string keys):

    * raw model output from browser workers gets what the local pipeline does
      for the same model family (e.g. LightOnOCR's invented image
      descriptions);
    * regions are reduced to well-formed ones (`clean_regions/1`).
  """
  def clean(attrs) do
    attrs
    |> clean_text()
    |> Map.update("regions", [], &clean_regions/1)
    |> clean_region_texts()
  end

  defp clean_text(%{"pipeline" => p, "text" => t} = attrs) when is_binary(t),
    do: %{attrs | "text" => text_cleaner(p).(t)}

  defp clean_text(attrs), do: attrs

  # region mode: each region carries its own reading, which needs the same cleanup
  defp clean_region_texts(%{"pipeline" => p, "regions" => rs} = attrs) when is_list(rs) do
    f = text_cleaner(p)

    rs =
      Enum.map(rs, fn
        %{"text" => t} = r when is_binary(t) -> %{r | "text" => f.(t)}
        r -> r
      end)

    %{attrs | "regions" => rs}
  end

  defp clean_region_texts(attrs), do: attrs

  # what PageProcessor's postprocess does for the same model family
  defp text_cleaner("browser-lighton" <> _), do: &OcrRunner.HtmlText.strip_figure_descriptions/1
  # Chandra answers in HTML
  defp text_cleaner("browser-chandra" <> _), do: &OcrRunner.HtmlText.to_text/1
  # Nemotron Parse sends its raw tagged blocks
  defp text_cleaner("browser-nemotron"), do: &OcrRunner.PageProcessor.nemotron_text/1
  defp text_cleaner(_), do: & &1

  @max_regions 500
  @region_keys ~w(bbox label raw_label score order text model tier flags attempts area)

  @doc """
  Regions from volunteers are untrusted: keep at most #{@max_regions} that
  have a four-number `bbox` and a short string `label`, and only the keys the
  reader and exports use (#{Enum.join(@region_keys, ", ")}).
  """
  def clean_regions(regions) when is_list(regions) do
    regions
    |> Enum.filter(&region?/1)
    |> Enum.take(@max_regions)
    |> Enum.map(&(&1 |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.take(@region_keys)))
  end

  def clean_regions(_), do: []

  defp region?(%{} = r) do
    bbox = r["bbox"] || r[:bbox]
    label = r["label"] || r[:label]

    match?([_, _, _, _], bbox) and Enum.all?(bbox, &is_number/1) and
      is_binary(label) and byte_size(label) <= 40
  end

  defp region?(_), do: false

  # Score against the known text; never touches the page's own OCR.
  defp score_gold(page, worker, attrs) do
    attrs = attrs |> Map.new(fn {k, v} -> {to_string(k), v} end) |> clean()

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
      "direction" => to_string(hints[:direction] || "ltr"),
      # like a catalog language, so gold pages route like real ones
      "language" => gold_language(ep.category)
    }
  end

  @languages %{"en" => "English", "es" => "Spanish", "el" => "Greek", "ru" => "Russian"}
  defp gold_language(category), do: @languages[category |> String.split("_") |> hd()]

  @doc false
  def settle(%Page{} = page) do
    cs =
      Repo.all(
        from c in Contribution,
          where: c.page_id == ^page.id and c.status not in ["rejected", "superseded"],
          order_by: c.id
      )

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

  @doc """
  Make pages of an item available to volunteers (`replication` copies
  each). `pages` limits it to those canvas indexes.

  Items on `auto`/`auto-accurate` (or no pipeline) are sorted by volunteers
  ("route" tasks). An item whose pipeline was chosen by hand skips that:
  its pages are routed to that pipeline here.
  """
  def offer_item(item_id, replication \\ 1, pages \\ nil) do
    pages_q =
      from(p in Page, where: p.item_id == ^item_id and p.status not in ["done", "gold"])
      |> then(fn q -> if pages, do: where(q, [p], p.canvas_index in ^pages), else: q end)

    result =
      Repo.update_all(pages_q,
        set: [status: "offered", replication: replication, leased_by: nil, lease_expires_at: nil]
      )

    case Repo.get(OcrRunner.Library.Item, item_id) do
      %{pipeline: p} when is_binary(p) and p not in ["auto", "auto-accurate"] ->
        route = %{"pipeline" => p, "reason" => "chosen for this item", "routed_by" => "operator"}
        from(p in pages_q, where: unrouted(p.route)) |> Repo.update_all(set: [route: route])

      _ ->
        :ok
    end

    Library.refresh_item_status(item_id)
    result
  end

  @doc """
  Re-run pages with volunteers: earlier readings are marked `superseded`
  (they no longer count, and their readers may read the page again), routes
  are cleared, and the pages are offered again, done ones included.
  """
  def reoffer_item(item_id, replication \\ 1) do
    page_ids = from(p in Page, where: p.item_id == ^item_id and p.status != "gold", select: p.id)

    from(c in Contribution,
      where: c.page_id in subquery(page_ids) and c.status not in ["gold", "rejected"]
    )
    |> Repo.update_all(set: [status: "superseded"])

    from(p in Page, where: p.id in subquery(page_ids))
    |> Repo.update_all(set: [status: "queued", route: nil])

    offer_item(item_id, replication)
  end
end
