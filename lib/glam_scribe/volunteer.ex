defmodule GlamScribe.Volunteer do
  @moduledoc """
  Coordinator for distributed OCR: hands pages to remote workers
  (collaborators' machines today, browsers later) and collects results.

  The protocol is deliberately small:

    1. `lease/2` — a worker asks for work and gets one page (IIIF image
       service + catalog hints) that it hasn't already done. The lease
       expires after `lease_seconds`, so crashed workers don't strand pages.
    2. `submit/4` — the worker posts its text, regions and provenance. It
       must hold a live lease on the page, the page must be routed to a
       pipeline its token may run, and the submission names that pipeline
       and passes `GlamScribe.Volunteer.Submission`'s validation.
    3. When a page has `replication` contributions it is settled:
       * 1 contribution (trusted collaborators): accepted as-is;
       * 2+: compared pairwise with CER; if they agree within
         `agree_cer` the page is accepted, otherwise it's marked
         `disputed` for a trusted re-run.

  ## Trust

  Operator-configured and admin-issued tokens are trusted. Self-registered
  (browser-only) tokens aren't, but a single reading is accepted
  (`untrusted_replication/0`, default 1; set 2 to have every such page read
  twice and compared). They're checked instead on hidden gold pages
  (`gold_rate/0`): one whose gold readings are far off is suspended and
  everything they contributed rolled back, which puts their pages back in
  the queue (`auto_flag/1`). An untrusted router's "no text here" (`none`)
  decision, the only route that finishes a page without a reading (and one
  gold pages don't test), is held as a `route_proposal` until a second
  router agrees (`submit_route/4`).

  Admins can also suspend accounts (`suspend_account/2`) and roll back
  everything a worker contributed (`rollback_worker/1`) by hand.

  Accepted text is written to the page like a local run (pipeline prefixed
  `volunteer:`), so the reader, exports and dataset all see it.
  """

  import Ecto.Query
  require Logger
  alias GlamScribe.{Repo, Library, Metrics, RateLimiter}
  alias GlamScribe.Library.Page
  alias GlamScribe.Volunteer.{Account, Contribution, Presence}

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
  @open_items_shown 6
  @hour_ms 3_600_000

  def config, do: Application.get_env(:glam_scribe, __MODULE__, [])
  def lease_seconds, do: Keyword.get(config(), :lease_seconds, 15 * 60)
  def agree_cer, do: Keyword.get(config(), :agree_cer, 0.05)
  @doc "Share of leases that are hidden gold pages (known answers), 0.0–1.0."
  def gold_rate, do: Keyword.get(config(), :gold_rate, 0.0)

  @doc """
  When `auto_flag/1` suspends a self-registered volunteer: a mean gold CER
  above `flag_cer` (default 0.5, far worse than any model we route to)
  over at least `flag_min_gold` gold readings (default 3).
  """
  def flag_cer, do: Keyword.get(config(), :flag_cer, 0.5)
  def flag_min_gold, do: Keyword.get(config(), :flag_min_gold, 3)

  @doc """
  Agreeing readings a page needs when an untrusted (self-registered,
  browser-only) token reads it (`config :glam_scribe, GlamScribe.Volunteer,
  untrusted_replication: 2`). The default, 1, accepts a single reading:
  reading every page twice costs volunteers half their work, so bad readers
  are caught by hidden gold pages instead (`auto_flag/1`).
  """
  def untrusted_replication, do: Keyword.get(config(), :untrusted_replication, 1)

  @doc """
  How many degenerate readings (`GlamScribe.Quality.degenerate?/1`: no
  letter or digit, like the "!" a GPU computing NaN produces; or
  `GlamScribe.Quality.stuck?/2`: one token from the first, like the
  "热线" another GPU gave for a page of English) a page turns away before
  it takes one (`degenerate_retries`, default 2). A rejected
  reading sends the page straight back to the queue, for other volunteers
  (never its reader again); the cap keeps a page whose only marks really
  are punctuation, or an empty sheet a model reads as "...", from going
  round every volunteer.
  """
  def degenerate_retries, do: Keyword.get(config(), :degenerate_retries, 2)

  @doc """
  Live leases one worker may hold at once (`max_leases: [browser: 2,
  trusted: 8]`): self-registered (browser-only) tokens and trusted ones
  (admin-issued, operator-configured). A lease beyond the cap releases the
  worker's oldest other leases.
  """
  def max_leases(browser_only?), do: limit(:max_leases, browser_only?, 2, 8)

  @doc """
  Leases one worker may be granted per hour (`leases_per_hour: [browser:
  900, trusted: 3600]`), renewals included, so renewing forever can't hold
  pages without bound. Over it, `lease/2` is `{:error, {:rate_limited,
  retry_after_seconds}}`.
  """
  def leases_per_hour(browser_only?), do: limit(:leases_per_hour, browser_only?, 900, 3600)

  @doc "New accounts `register/2` allows per client IP per hour (`registrations_per_ip_per_hour`)."
  def registrations_per_ip_per_hour, do: Keyword.get(config(), :registrations_per_ip_per_hour, 10)

  defp limit(key, browser_only?, browser, trusted) do
    limits = Keyword.get(config(), key, [])

    if browser_only?,
      do: Keyword.get(limits, :browser, browser),
      else: Keyword.get(limits, :trusted, trusted)
  end

  @doc """
  Whether anyone may self-register (`register/1`). `:open` (default) for
  public volunteering, `:closed` when only configured and admin-issued
  tokens may work.
  """
  def registration, do: Keyword.get(config(), :registration, :open)

  @doc """
  Map a bearer token to a worker name: configured collaborator tokens
  (`OCR_VOLUNTEER_TOKENS`) first, then volunteer accounts.
  """
  def worker_for_token(token) do
    case authenticate(token) do
      {:ok, %{name: name}} -> {:ok, name}
      _ -> :error
    end
  end

  @doc """
  Who a bearer token belongs to and what it may do:
  `{:ok, %{name: name, cli?: boolean}}` or `:error`. `cli?` tokens may
  lease pages for pipelines that don't run in a browser (the command-line
  worker's): operator-configured tokens (`OCR_VOLUNTEER_TOKENS`) and
  admin-issued accounts. Self-registered tokens are browser-only. A
  suspended account's token is `{:error, :suspended}`.
  """
  def authenticate(token) when is_binary(token) and token != "" do
    tokens = Keyword.get(config(), :tokens, %{})

    configured =
      Enum.find_value(tokens, fn {t, name} ->
        if Plug.Crypto.secure_compare(t, token), do: {:ok, %{name: name, cli?: true}}
      end)

    configured ||
      case Repo.get_by(Account, token_hash: Account.hash(token)) do
        %Account{suspended_at: %DateTime{}} -> {:error, :suspended}
        %Account{name: name, admin_issued: cli?} -> {:ok, %{name: name, cli?: cli?}}
        nil -> :error
      end
  end

  def authenticate(_), do: :error

  @doc """
  Self-register a volunteer (a browser-only token). Returns
  `{:ok, account, token}`; the token is only ever available here. Names
  used by configured tokens are reserved.

  With `ip:` (the client's address, `GlamScribeWeb.ClientIP`) at most
  `registrations_per_ip_per_hour/0` attempts per address and hour are
  allowed; beyond that it's `{:error, {:rate_limited, retry_after_seconds}}`.
  Options: `:ip`, `:now` (milliseconds, tests).
  """
  def register(name, opts \\ []) do
    case opts[:ip] do
      nil ->
        create_account(name, %Account{})

      ip ->
        now = Keyword.get_lazy(opts, :now, &RateLimiter.now_ms/0)

        case RateLimiter.hit({:register, ip}, registrations_per_ip_per_hour(), @hour_ms, now) do
          :ok -> create_account(name, %Account{})
          {:error, ms} -> {:error, {:rate_limited, RateLimiter.retry_after_seconds(ms)}}
        end
    end
  end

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

  @doc """
  Volunteer accounts for the admin page, newest first (at most `limit`),
  optionally filtered by a name fragment, with each worker's live
  (`submitted`/`accepted`/`disputed`) readings counted:
  `[%{account: account, readings: n}]`.
  """
  def list_accounts(query \\ "", limit \\ 50) do
    readings =
      from c in Contribution,
        where: c.status in ["submitted", "accepted", "disputed"],
        group_by: c.worker,
        select: %{worker: c.worker, n: count(c.id)}

    from(a in Account,
      left_join: r in subquery(readings),
      on: r.worker == a.name,
      order_by: [desc: a.id],
      limit: ^limit,
      select: %{account: a, readings: coalesce(r.n, 0)}
    )
    |> then(fn q ->
      case String.trim(to_string(query)) do
        "" -> q
        text -> where(q, [a], ilike(a.name, ^"%#{escape_like(text)}%"))
      end
    end)
    |> Repo.all()
  end

  defp escape_like(text), do: String.replace(text, ~r/[\\%_]/, "\\\\\\0")

  @doc "A volunteer account by id, or nil."
  def get_account(id), do: Repo.get(Account, id)

  @doc """
  What a worker has submitted, for an admin looking into them: how many
  readings of each status, and their gold pages' count and mean CER
  (`auto_flag/1` suspends above `flag_cer/0`).
  """
  def worker_summary(worker) do
    by_status =
      from(c in Contribution,
        where: c.worker == ^worker,
        group_by: c.status,
        select: {c.status, count(c.id)}
      )
      |> Repo.all()
      |> Map.new()

    %{by_status: by_status, gold: gold_stats(worker)}
  end

  @doc """
  A worker's readings, newest first (at most `limit`; `status` for one
  status only): each with its page (item, canvas) and the first 600
  characters of its text, and of the known answer for a gold page. Not the
  whole texts: a page's text can run to 40,000 characters.
  """
  def worker_readings(worker, opts \\ []) do
    from(c in Contribution,
      join: p in Page,
      on: p.id == c.page_id,
      where: c.worker == ^worker,
      order_by: [desc: c.inserted_at, desc: c.id],
      limit: ^Keyword.get(opts, :limit, 200),
      select: %{
        id: c.id,
        status: c.status,
        pipeline: c.pipeline,
        agreement_cer: c.agreement_cer,
        provenance: c.provenance,
        inserted_at: c.inserted_at,
        text: fragment("left(?, 600)", c.text),
        text_length: fragment("coalesce(length(?), 0)", c.text),
        gold: fragment("left(?, 600)", p.gold_text),
        page_id: p.id,
        item_id: p.item_id,
        canvas_index: p.canvas_index
      }
    )
    |> then(fn q ->
      case Keyword.get(opts, :status) do
        nil -> q
        status -> where(q, [c], c.status == ^status)
      end
    end)
    |> Repo.all()
  end

  @doc "Suspend an account: its token stops authenticating. `by` is the admin's email."
  def suspend_account(id, by) when is_binary(by) do
    with %Account{} = a <- Repo.get(Account, id) || {:error, :not_found} do
      a
      |> Ecto.Changeset.change(
        suspended_at: DateTime.utc_now() |> DateTime.truncate(:second),
        suspended_by: by
      )
      |> Repo.update()
    end
  end

  @doc "Lift a suspension."
  def unsuspend_account(id) do
    with %Account{} = a <- Repo.get(Account, id) || {:error, :not_found} do
      a |> Ecto.Changeset.change(suspended_at: nil, suspended_by: nil) |> Repo.update()
    end
  end

  defp create_account(name, %Account{} = account) do
    token = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    reserved = config() |> Keyword.get(:tokens, %{}) |> Map.values()

    %{account | token_hash: Account.hash(token)}
    |> Account.changeset(%{name: name})
    |> Ecto.Changeset.validate_exclusion(:name, reserved, message: "That name is taken.")
    |> Repo.insert()
    |> case do
      {:ok, account} -> {:ok, account, token}
      error -> error
    end
  end

  @doc "Subscribe to `{:contribution, event}` messages for every non-gold submission."
  def subscribe, do: Phoenix.PubSub.subscribe(GlamScribe.PubSub, @topic)

  # (gold submissions are never broadcast: submit/4 skips them, so workers
  # can't learn which pages are tests)
  defp broadcast(%Contribution{} = c) do
    c = Repo.preload(c, page: :item)
    Phoenix.PubSub.broadcast(GlamScribe.PubSub, @topic, {:contribution, event(c)})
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

    # items volunteers can still work on, nearest finished first: a short
    # list however many items have ever been read
    open_items =
      from(p in Page,
        join: i in assoc(p, :item),
        where:
          p.item_id in subquery(
            from w in Page, where: w.status in @workable, distinct: true, select: w.item_id
          ),
        group_by: [i.id, i.label],
        select: %{
          id: i.id,
          label: i.label,
          open: sum(fragment("CASE WHEN ? IN ('offered','leased') THEN 1 ELSE 0 END", p.status)),
          done: sum(fragment("CASE WHEN ? = 'done' THEN 1 ELSE 0 END", p.status))
        }
      )
      |> Repo.all()
      |> Enum.sort_by(&{-&1.done / max(&1.done + &1.open, 1), &1.label || &1.id})

    %{
      pages_done:
        Repo.one(from p in Page, where: like(p.pipeline, "volunteer:%"), select: count()),
      pages_open: Repo.one(from p in Page, where: p.status in @workable, select: count()),
      demand: cached_demand(nil),
      # for the volunteer's "whose pages" choice
      institutions: GlamScribe.Institutions.with_waiting_pages(),
      volunteers: length(leaderboard),
      leaderboard: leaderboard,
      recent: recent,
      open_items: Enum.take(open_items, @open_items_shown),
      open_items_count: length(open_items)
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
      reading work is limited to `GlamScribe.Models.browser_pipelines/0`,
      whatever it claims to host. Default `false` (trusted callers).
    * `:scripts` — writing systems the worker reads; only items whose catalog
      hints fit.
    * `:institutions` — the volunteer's preference: domains
      (`["princeton.edu", "yale.edu"]`) whose items it reads and sorts,
      still in queue order. Absent or empty: anything. Unknown or
      unapproved domains are ignored, so a preference naming none of ours
      gets no work (`GlamScribe.Institutions.preference_ids/1`). Hidden test
      (gold) pages aren't any institution's and are served regardless, so a
      preference can't be used to dodge them.
    * `:avoid_hosts` — image hosts the worker can't reach for now (a
      library throttling it, or down): no pages served from them, nor
      from the books of their institutions (`Institutions.host_ids/1`), so
      the worker reads something else meanwhile instead of being handed
      the page it just gave up on.
    * `:item_id`, `:gold` (force/skip a hidden test page), `:now` (tests).

  Every call also records the worker's presence (what it hosts, when it was
  last seen). Returns `{:ok, unit}`, `:none`, or `{:error, {:rate_limited,
  retry_after_seconds}}` past `leases_per_hour/1`.

  A worker holds at most `max_leases/1` live leases: a new one releases its
  oldest others back to the queue (rather than refusing, so a worker that
  crashed and lost track of its pages isn't locked out until they expire).
  Pages are picked with `FOR UPDATE SKIP LOCKED`, so concurrent leases never
  get the same page.
  """
  def lease(worker, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now()) |> DateTime.truncate(:second)
    browser_only? = Keyword.get(opts, :browser_only, false)
    key = {:lease, worker}
    limit = leases_per_hour(browser_only?)
    now_ms = DateTime.to_unix(now, :millisecond)

    case RateLimiter.check(key, limit, @hour_ms, now_ms) do
      {:error, ms} ->
        {:error, {:rate_limited, RateLimiter.retry_after_seconds(ms)}}

      :ok ->
        result = do_lease(worker, now, browser_only?, opts)
        # only granted leases count toward the hourly limit
        if result != :none, do: RateLimiter.hit(key, limit, @hour_ms, now_ms)
        result
    end
  end

  defp do_lease(worker, now, browser_only?, opts) do
    tasks = opts |> Keyword.get(:tasks, ["ocr"]) |> known_tasks()
    pipelines = opts[:pipelines] |> capped() |> leasable(browser_only?)
    record_presence(worker, pipelines, tasks, now)
    institutions = GlamScribe.Institutions.preference_ids(opts[:institutions])
    avoid = avoiding(opts[:avoid_hosts])

    gold? = Keyword.get_lazy(opts, :gold, fn -> :rand.uniform() < gold_rate() end)

    # Each pick locks its page row (FOR UPDATE SKIP LOCKED): a concurrent
    # lease skips it instead of reading it as free, so two leases never get
    # the same page.
    Repo.transaction(fn ->
      pick =
        cond do
          "ocr" not in tasks ->
            nil

          page = gold? && is_nil(opts[:item_id]) && next_gold(worker, now, pipelines) ->
            {"ocr", page}

          page =
              next_page(worker, now, opts, pipelines, institutions, avoid) ->
            {"ocr", page}

          true ->
            nil
        end ||
          if "route" in tasks do
            if page = next_unrouted(worker, now, opts[:item_id], institutions, avoid),
              do: {"route", page}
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

          release_extra_leases(worker, page.id, now, max_leases(browser_only?))
          page = %{Repo.preload(page, :item) | lease_expires_at: expires, leased_by: worker}
          {:ok, unit(page, task)}
      end
    end)
    # nothing in the transaction rolls back; failures raise
    |> then(fn {:ok, result} -> result end)
  end

  # A worker holds at most `max` live leases: taking one more releases its
  # oldest others (they go back to the queue), so leasing with a different
  # item_id can't pile up pages. Rows another transaction has locked (the
  # same worker leasing concurrently) are skipped rather than waited for,
  # so two of its leases can't deadlock.
  defp release_extra_leases(worker, keep_id, now, max) do
    held =
      Repo.all(
        from p in Page,
          where: p.leased_by == ^worker and p.lease_expires_at > ^now and p.id != ^keep_id,
          order_by: [desc: p.lease_expires_at, desc: p.id],
          select: p.id,
          lock: "FOR UPDATE SKIP LOCKED"
      )

    case Enum.drop(held, max - 1) do
      [] -> :ok
      ids -> release_leases(ids)
    end
  end

  defp release_leases(ids) do
    from(p in Page,
      where: p.id in ^ids,
      update: [
        set: [
          leased_by: nil,
          lease_expires_at: nil,
          # gold pages keep their own status
          status: fragment("CASE WHEN ? = 'leased' THEN 'offered' ELSE ? END", p.status, p.status)
        ]
      ]
    )
    |> Repo.update_all([])
  end

  @tasks ~w(route ocr)
  @max_pipelines 32

  # what a worker says about itself is stored (presence): keep it small
  defp known_tasks(tasks) when is_list(tasks),
    do: tasks |> Enum.filter(&(&1 in @tasks)) |> Enum.uniq()

  defp known_tasks(_), do: ["ocr"]

  defp capped(nil), do: nil

  defp capped(pipelines) when is_list(pipelines) do
    pipelines
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) <= 64))
    |> Enum.uniq()
    |> Enum.take(@max_pipelines)
  end

  defp capped(_), do: []

  # a browser-only token only ever gets browser pipelines' pages
  defp leasable(pipelines, false), do: pipelines
  defp leasable(nil, true), do: GlamScribe.Models.browser_pipelines()

  defp leasable(pipelines, true),
    do: Enum.filter(pipelines, &(&1 in GlamScribe.Models.browser_pipelines()))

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

  defp next_page(worker, now, opts, pipelines, institutions, avoid) do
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
      where: subquery(contribution_count) < p.replication
    )
    |> free_or_mine(worker, now)
    |> hosted(pipelines)
    |> not_from(avoid)
    |> nearest_done_first(fn books ->
      books
      |> maybe_book(opts[:item_id])
      |> maybe_scripts(opts[:scripts])
      |> books_from_institutions(institutions)
      |> books_not_from(avoid)
    end)
  end

  # {institution ids, image service prefixes} of the hosts a worker avoids
  defp avoiding(hosts) when is_list(hosts) and hosts != [],
    do: {GlamScribe.Institutions.host_ids(hosts), Enum.map(hosts, &"https://#{&1}/%")}

  defp avoiding(_), do: nil

  defp not_from(q, nil), do: q

  defp not_from(q, {_ids, prefixes}),
    do: Enum.reduce(prefixes, q, fn pre, q -> where(q, [p], not like(p.image_service, ^pre)) end)

  defp books_not_from(q, {[_ | _] = ids, _}),
    do: where(q, [b], is_nil(b.institution_id) or b.institution_id not in ^ids)

  defp books_not_from(q, _), do: q

  # pages of items from the preferred institutions (nil: any)
  defp from_institutions(q, nil), do: q

  defp from_institutions(q, ids) when is_list(ids),
    do: where(q, [p], p.item_id in subquery(institution_items(ids)))

  defp institution_items(ids),
    do: from(i in GlamScribe.Library.Item, where: i.institution_id in ^ids, select: i.id)

  # books from the preferred institutions (nil: any)
  defp books_from_institutions(q, nil), do: q

  defp books_from_institutions(q, ids) when is_list(ids),
    do: where(q, [b], b.institution_id in ^ids)

  # only pages routed to a pipeline this worker hosts (nil: anything)
  defp hosted(q, nil), do: q

  defp hosted(q, pipelines) when is_list(pipelines) do
    where(q, [p], route_field(p.route, "pipeline") in ^pipelines)
  end

  # A page nobody has routed yet: a hidden test (gold) page, so test pages
  # get routed like everything else and their units look the same (there
  # are few, and each is sorted once), or else open volunteer work on an
  # item that uses the router (pipeline auto).
  defp next_unrouted(worker, now, item_id, institutions, avoid) do
    unrouted_gold(worker, now, item_id) ||
      from(p in Page, where: unrouted(p.route) and p.status in @workable)
      |> free_or_mine(worker, now)
      |> not_from(avoid)
      |> nearest_done_first(fn books ->
        books
        |> where([b], is_nil(b.pipeline) or b.pipeline == "auto")
        |> maybe_book(item_id)
        |> books_from_institutions(institutions)
        |> books_not_from(avoid)
      end)
  end

  # gold pages are sorted whatever the worker's institution preference
  defp unrouted_gold(worker, now, item_id) do
    from(p in Page,
      where: unrouted(p.route) and not is_nil(p.gold_text) and p.status not in @workable,
      order_by: [asc: p.item_id, asc: p.canvas_index],
      limit: 1
    )
    |> free_or_mine(worker, now)
    |> maybe_item(item_id)
    |> lock_pick()
    |> Repo.one()
  end

  # The first of `pages` (in page order) from the book with the fewest pages
  # left, so books get finished rather than all creeping along together.
  # Books are walked in that order (an index on items) and each is probed
  # for a page (indexes on its open pages), stopping at the first found: a
  # lease costs about the same with a million pages waiting as with a few.
  # `books` narrows the books considered.
  defp nearest_done_first(pages, books) do
    pick =
      from([p] in pages,
        where: p.item_id == parent_as(:book).id,
        order_by: [asc: p.canvas_index],
        limit: 1,
        select: %{id: p.id}
      )
      |> lock_pick()

    from(b in GlamScribe.Library.Item,
      as: :book,
      # (an item is "processing" while it has open pages; "queued" too, in
      # case a path that opened pages left its status behind)
      where: b.status in ["queued", "processing"],
      inner_lateral_join: p in subquery(pick),
      on: true,
      order_by: [asc: b.page_count - b.pages_done, asc: b.id],
      limit: 1,
      select: p.id
    )
    |> books.()
    |> Repo.one()
    |> case do
      nil -> nil
      id -> Repo.get!(Page, id)
    end
  end

  # lock only the page row (not joined items, which concurrent leases share)
  defp lock_pick(q), do: lock(q, [p], fragment("FOR UPDATE OF ? SKIP LOCKED", p))

  defp maybe_scripts(q, nil), do: q

  defp maybe_scripts(q, scripts) do
    accepted = scripts |> GlamScribe.Scripts.parse() |> Enum.map(&to_string/1)

    # every expected script of the book must be one the worker reads (a
    # book without an expected_scripts list matches anyone)
    from i in q,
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
  defp next_gold(worker, now, pipelines) do
    from(p in Page,
      where: not is_nil(p.gold_text) and p.id not in subquery(done_by(worker)),
      # pages currently in normal volunteer work are never used as gold
      where: p.status not in @workable,
      order_by: fragment("random()"),
      limit: 1
    )
    |> free_or_mine(worker, now)
    |> hosted(pipelines)
    |> lock_pick()
    |> Repo.one()
  end

  defp maybe_item(q, nil), do: q
  defp maybe_item(q, id), do: where(q, [p], p.item_id == ^id)

  defp maybe_book(q, nil), do: q
  defp maybe_book(q, id), do: where(q, [b], b.id == ^id)

  @doc "The work unit sent to a worker: everything needed to route or OCR the page."
  def unit(%Page{} = page, task) do
    hints = GlamScribe.Router.page_hints(page.item)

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
  defp public_route(route) when is_map(route), do: Map.drop(route, ["routed_by", "proposed_by"])
  defp public_route(_), do: nil

  @router_keys ~w(scripts material material_p material_probs layout has_text rotate rotate_source table_kind)

  @doc """
  What's waiting and who could do it: `to_route` (pages nobody has sorted
  yet; any worker that accepts "route" tasks can), and per routed pipeline
  the number of `waiting` pages and of `hosts` online (workers seen within
  a lease period that host it), whether it runs in a `browser`, and the
  `reasons` the router gave (`[%{reason, pages}]`, e.g. "Chinese table of
  contents"). A pipeline with waiting pages and no hosts is work nobody is
  running right now. Browsers use this to decide which model, if any, is
  worth loading.

  With `institutions: domains` (a volunteer's preference, as in `lease/2`)
  the page counts only cover those institutions' items.
  """
  def demand(now \\ DateTime.utc_now(), opts \\ []),
    do: demand_for(now, GlamScribe.Institutions.preference_ids(opts[:institutions]))

  @doc """
  `demand/2` for the workers' poll (`GET /api/v1/demand`), which every
  worker sends: computed at most once per
  `GlamScribe.Volunteer.SummaryCache.demand_interval_ms/0` per preference,
  as the counts read most of the open pages. Keyed by the approved
  institutions the preference names, so made-up domains can't grow the
  cache.
  """
  def cached_demand(domains) do
    ids = GlamScribe.Institutions.preference_ids(domains)

    GlamScribe.Volunteer.SummaryCache.get(
      key: {:demand, ids && Enum.sort(ids)},
      interval_ms: GlamScribe.Volunteer.SummaryCache.demand_interval_ms(),
      compute: fn -> demand_for(DateTime.utc_now(), ids) end
    )
  end

  defp demand_for(now, institutions) do
    to_route =
      Repo.one(
        from(p in Page, where: p.status in @workable and unrouted(p.route), select: count())
        |> from_institutions(institutions)
      )

    # pages waiting per pipeline, and why the router sent them there
    by_reason =
      from(p in Page,
        where: p.status in @workable and not unrouted(p.route),
        group_by: [route_field(p.route, "pipeline"), route_field(p.route, "reason")],
        select: {route_field(p.route, "pipeline"), route_field(p.route, "reason"), count()}
      )
      |> from_institutions(institutions)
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
            browser: p in GlamScribe.Models.browser_pipelines(),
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
  (`GlamScribe.RawClassification`): the coordinator makes every decision, so
  workers only run models. Invalid input is `{:error, :invalid_classification}`.
  """
  def submit_route_raw(worker, page_id, raw, opts \\ []) do
    with {:ok, c} <- GlamScribe.RawClassification.classify(no_nul(raw)) do
      submit_route(worker, page_id, Map.put(c, "input", "raw"), opts)
    end
  end

  @doc """
  Record a volunteer's page-picker result for `page_id` (a `"route"` unit).
  `classification` is the router's output (`scripts`, `material`, `layout`,
  `has_text`, `rotate`, …). The coordinator applies the routing table
  (`GlamScribe.PageRouter.decide/3`, a lookup, not a model) with the item's
  catalog hints (the `:volunteer` table: most accurate, or a fast browser
  model where evals show it's as good) and stores the route; the page
  then goes only to workers hosting that pipeline. Older workers send this; current ones send raw
  model outputs (`submit_route_raw/4`).

  The caller must hold a live lease on the unrouted page (a route unit from
  `lease/2`), and the page must be open volunteer work (`offered`/`leased`)
  or a hidden gold page (whose status and text a route never changes).

  A route to `none` (no text on the page) finishes the page without a
  reading. From an untrusted token (`browser_only: true`) it is only a
  proposal (`page.route_proposal`), checked by reading the page: it is
  routed to the model its kind of page would get if it had text
  (`GlamScribe.PageRouter.blank_check/3`), and an empty reading finishes it
  as blank (waiting for a second, different sorter left pages stuck when
  few volunteers sort). Any other route is stored at once.

  Returns `{:ok, route}` (with `"status"` `"routed"` or `"proposed"`) or
  `{:error, reason}`.
  """
  def submit_route(worker, page_id, classification, opts \\ []) do
    classification = no_nul(classification)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    untrusted? = Keyword.get(opts, :browser_only, false)

    Repo.transaction(fn ->
      page = locked_page(page_id) || Repo.rollback(:not_found)
      page = Repo.preload(page, :item)
      gold? = gold_unit?(page)

      cond do
        not is_nil(page.route) ->
          Repo.rollback(:already_routed)

        (reason = lease_problem(page, worker, now)) != nil ->
          Repo.rollback(reason)

        not gold? and page.status not in @workable ->
          Repo.rollback(:not_workable)

        not is_map(classification) or not is_list(classification["scripts"]) ->
          Repo.rollback(:invalid_classification)

        true ->
          route = decide_route(page, worker, classification)
          none? = route["pipeline"] == "none"

          {status, set, route} =
            cond do
              # a gold page's status and text are never touched
              gold? ->
                {"routed", [route: route], route}

              # an untrusted "none": a proposal, checked by reading the page
              none? and untrusted? ->
                check =
                  GlamScribe.PageRouter.blank_check(route, catalog(page), book_kind(page.item_id))

                {"proposed", [status: "offered", route_proposal: route, route: check], route}

              none? ->
                {"routed",
                 [
                   status: "done",
                   text: "",
                   regions: [],
                   pipeline: "volunteer:none",
                   route: route,
                   route_proposal: nil
                 ], route}

              true ->
                {"routed", [status: "offered", route: route, route_proposal: nil], route}
            end

          from(p in Page, where: p.id == ^page.id)
          |> Repo.update_all(
            set:
              set ++
                [leased_by: nil, lease_expires_at: nil, updated_at: NaiveDateTime.utc_now()]
          )

          Map.put(route, "status", status)
      end
    end)
    |> tap(fn
      {:ok, %{"pipeline" => "none", "status" => "routed"}} ->
        Library.refresh_item_status(Repo.get!(Page, page_id).item_id)

      _ ->
        :ok
    end)
  end

  # the catalog record: language, and (for Greek) title and date
  @doc """
  The kind of page most of a book's sorted pages with text are:
  `%{"material" => ..., "scripts" => [...]}`, or `%{}` when none are sorted
  yet (or only by hand, which records no kind). For checking pages called
  blank (`GlamScribe.PageRouter.blank_check/3`).
  """
  def book_kind(item_id) do
    from(p in Page,
      where:
        p.item_id == ^item_id and is_nil(p.gold_text) and
          route_field(p.route, "pipeline") != "none" and
          route_field(p.route, "material") not in ["none"] and
          is_nil(route_field(p.route, "check")),
      group_by: [route_field(p.route, "material"), fragment("?->'scripts'", p.route)],
      order_by: [desc: count(p.id)],
      limit: 1,
      select: %{
        "material" => route_field(p.route, "material"),
        "scripts" => fragment("?->'scripts'", p.route)
      }
    )
    |> Repo.one()
    |> Kernel.||(%{})
  end

  defp catalog(page),
    do: %{language: (page.item.route || %{})["language"], metadata: page.item.metadata}

  defp decide_route(page, worker, classification) do
    hints = GlamScribe.Router.page_hints(page.item)
    catalog = catalog(page)

    classification
    |> Map.take(@router_keys)
    # the most accurate pick, or a fast browser model where our evals show
    # it's about as accurate (GlamScribe.RoutingPolicy, :volunteer)
    |> GlamScribe.PageRouter.decide(hints.expected_scripts, :volunteer, catalog)
    |> GlamScribe.Evals.json_safe()
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.put("routed_by", worker)
    # raw model outputs (decided here) or a worker-made classification
    |> Map.put("input", if(classification["input"] == "raw", do: "raw", else: "classification"))
  end

  defp locked_page(id) when is_integer(id),
    do: Repo.one(from p in Page, where: p.id == ^id, lock: "FOR UPDATE")

  defp locked_page(_), do: nil

  # a hidden test page (its own status, never in normal volunteer work)
  defp gold_unit?(%Page{gold_text: g, status: s}), do: is_binary(g) and s not in @workable

  # nil when `worker` holds a live lease on the page
  defp lease_problem(%Page{leased_by: w, lease_expires_at: exp}, worker, now) do
    cond do
      w != worker -> :not_leased
      is_nil(exp) or DateTime.compare(exp, now) != :gt -> :lease_expired
      true -> nil
    end
  end

  @doc """
  Record `worker`'s result for `page_id`. Checked, in order:

    * the worker holds a live lease on the page (`:not_leased`,
      `:lease_expired`);
    * the page is open volunteer work, or a hidden gold page
      (`:already_settled`);
    * the page is routed (`:unrouted`) to a pipeline the token may run:
      browser pipelines only for `browser_only: true` (`:pipeline_not_allowed`);
    * the submission is well-formed (`GlamScribe.Volunteer.Submission`;
      `{:error, changeset}`) and names the route's pipeline
      (`:pipeline_mismatch`).

  A `browser_only` (untrusted) reading raises the page's replication to
  `untrusted_replication/0`, so it is only accepted once another reading
  agrees. Returns `{:ok, contribution}` or `{:error, reason}`.

  A degenerate reading (no letter or digit, `GlamScribe.Quality.degenerate?/1`,
  or stuck on one token from the first, `GlamScribe.Quality.stuck?/2`)
  of open work is stored with status `rejected` and the page offered again
  (up to `degenerate_retries/0` times a page), so `{:ok, contribution}`
  can carry a rejected contribution.

  The CER comparisons a submission needs (against a gold page's known
  text, or against the page's other readings) are bounded
  (`GlamScribe.Metrics.bounded_cer/2`) and computed before the transaction,
  so no row lock or connection is held while they run.
  """
  def submit(worker, page_id, attrs, opts \\ []) do
    attrs = no_nul(attrs)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    untrusted? = Keyword.get(opts, :browser_only, false)
    scores = precompute_scores(page_id, worker, attrs, untrusted?, now)

    Repo.transaction(fn ->
      page = locked_page(page_id) || Repo.rollback(:not_found)
      gold? = gold_unit?(page)
      routed = route_pipeline(page.route)

      cond do
        (reason = lease_problem(page, worker, now)) != nil ->
          Repo.rollback(reason)

        not gold? and page.status not in @workable ->
          Repo.rollback(:already_settled)

        is_nil(routed) ->
          Repo.rollback(:unrouted)

        untrusted? and routed not in GlamScribe.Models.browser_pipelines() ->
          Repo.rollback(:pipeline_not_allowed)

        true ->
          attrs =
            case GlamScribe.Volunteer.Submission.validate(
                   attrs,
                   GlamScribe.Volunteer.Submission.bounds(page)
                 ) do
              {:ok, %{"pipeline" => ^routed} = attrs} -> prepare(attrs, page)
              {:ok, _} -> Repo.rollback(:pipeline_mismatch)
              {:error, cs} -> Repo.rollback(cs)
            end

          cond do
            gold? -> score_gold(page, worker, attrs, scores)
            turn_away?(page, attrs) -> reject_reading(page, worker, attrs)
            retile?(page, attrs) -> retile_reading(page, worker, attrs)
            true -> record_reading(page, worker, attrs, untrusted?, scores)
          end
      end
    end)
    |> tap(fn
      {:ok, %Contribution{status: "gold"}} ->
        auto_flag(worker)

      {:ok, c} ->
        item_id = Repo.get!(Page, c.page_id).item_id
        Library.refresh_item_status(item_id)
        # a finished page's text can tell an item's language when its
        # catalog record doesn't
        if c.status == "accepted", do: GlamScribe.ItemLanguage.update(item_id)
        # (the activity feed leaves rejected readings out)
        if c.status != "rejected", do: broadcast(c)

      _ ->
        :ok
    end)
  end

  # NUL characters dropped from a worker's strings, keys and values: JSON
  # allows "\u0000" (a model may emit one), PostgreSQL's text and jsonb
  # don't, and a submission with one raised instead of being stored (the
  # worker sent the page again, and again)
  defp no_nul(s) when is_binary(s), do: String.replace(s, <<0>>, "")
  defp no_nul(l) when is_list(l), do: Enum.map(l, &no_nul/1)

  defp no_nul(m) when is_map(m) and not is_struct(m),
    do: Map.new(m, fn {k, v} -> {no_nul(k), no_nul(v)} end)

  defp no_nul(x), do: x

  # The comparisons submit/4 will make, computed outside its transaction:
  # `%{{ref, hyp} => cer}`. Whatever is missing by then (another reading
  # arrived meanwhile, or the submission is refused anyway) is computed
  # where it's needed (`cer/4`). Only for a live lease on open work, so a
  # submission that will be refused costs no comparison.
  defp precompute_scores(page_id, worker, attrs, untrusted?, now) do
    with %Page{} = page <- is_integer(page_id) && Repo.get(Page, page_id),
         nil <- lease_problem(page, worker, now),
         true <- gold_unit?(page) or page.status in @workable,
         {:ok, valid} <-
           GlamScribe.Volunteer.Submission.validate(
             attrs,
             GlamScribe.Volunteer.Submission.bounds(page)
           ) do
      text = clean(valid)["text"]

      if gold_unit?(page) do
        %{{page.gold_text, text} => score_text(page.gold_text, text, :gold)}
      else
        readings =
          Repo.all(
            from c in Contribution,
              where: c.page_id == ^page.id and c.status not in ["rejected", "superseded"],
              order_by: c.id,
              select: c.text
          ) ++ [text]

        needed =
          if untrusted?,
            do: max(page.replication, untrusted_replication()),
            else: page.replication

        case readings do
          [first | rest] when length(readings) >= needed ->
            Map.new(rest, &{{first, &1}, score_text(first, &1, :agreement)})

          _ ->
            %{}
        end
      end
    else
      _ -> %{}
    end
  end

  defp cer(scores, ref, hyp, kind \\ :agreement),
    do: Map.get_lazy(scores, {ref, hyp}, fn -> score_text(ref, hyp, kind) end)

  # Bounded CER, reported as telemetry (`[:glam_scribe, :volunteer, :score]`:
  # characters compared, the outcome, and whether a transaction was open,
  # which it shouldn't be for submissions).
  defp score_text(ref, hyp, kind) do
    result = Metrics.bounded_cer(hyp, ref)

    :telemetry.execute(
      [:glam_scribe, :volunteer, :score],
      %{compared: result.compared},
      %{kind: kind, outcome: result.outcome, in_transaction: Repo.in_transaction?()}
    )

    result.cer
  end

  defp route_pipeline(%{"pipeline" => p}) when is_binary(p), do: p
  defp route_pipeline(_), do: nil

  # (refused only for a second reading by the same worker. Cleanup can
  # leave no text, e.g. Chandra's image-only HTML for a blank
  # sheet, or a LightOn reading that was only an invented figure
  # description: stored as an empty reading, so the page settles like any
  # other instead of returning to its reader)
  defp insert_contribution(page, worker, attrs) do
    {raw, attrs} = Map.pop(attrs, "raw_output")
    raw_gz = if is_binary(raw) and raw != attrs["text"], do: :zlib.gzip(raw)

    %Contribution{page_id: page.id, worker: worker, raw_gz: raw_gz}
    |> Contribution.changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, c} -> c
      {:error, cs} -> Repo.rollback(cs)
    end
  end

  defp record_reading(page, worker, attrs, untrusted?, scores) do
    c = insert_contribution(page, worker, attrs)

    # an untrusted reading waits for another that agrees
    replication =
      if untrusted?, do: max(page.replication, untrusted_replication()), else: page.replication

    from(p in Page, where: p.id == ^page.id)
    |> Repo.update_all(set: [leased_by: nil, lease_expires_at: nil, replication: replication])

    settle(Repo.reload!(page), scores)
    Repo.reload!(c)
  end

  # a degenerate reading (Quality.degenerate?/1), while the page has turned
  # away fewer than `degenerate_retries/0` readings
  defp turn_away?(page, attrs) do
    degenerate_reading?(attrs) and
      Repo.aggregate(
        from(c in Contribution, where: c.page_id == ^page.id and c.status == "rejected"),
        :count
      ) < degenerate_retries()
  end

  # The browser models that can read a page in tiles (browser_worker/ocr.js's
  # recognizeRegions), with the token limit each reads a page with unless
  # its route says (ocr.js MODELS' maxNewTokens; 2048 when unset). Kraken
  # reads lines, with no token limit to run out of.
  @tileable %{
    "browser-lighton3-1b" => 8192,
    "browser-lighton3-4b" => 2048,
    "browser-chandra2" => 4096
  }

  # a reading cut off by its token limit (a page too dense for one reading),
  # by a model that can read tiles, of a page not yet read in tiles
  defp retile?(page, attrs) do
    attrs["provenance"]["truncated"] == true and Map.has_key?(@tileable, attrs["pipeline"]) and
      page.route["dense"] != true
  end

  # An accepted reading that was cut off: said so (`truncated`), or, from a
  # worker before it said so, used every token its read allowed.
  defp cut_off?(%Contribution{pipeline: pipeline, provenance: prov}) do
    prov = prov || %{}
    limit = get_in(prov, ["read", "max_new_tokens"]) || @tileable[pipeline]

    prov["truncated"] == true or
      (is_integer(prov["new_tokens"]) and is_integer(limit) and prov["new_tokens"] >= limit)
  end

  @doc """
  Pages finished with a reading cut off by its token limit, before the
  coordinator noticed such readings (`submit/4` now sends the page back to be
  read in tiles): the reading is superseded and the page routed again in
  tiles (`GlamScribe.PageRouter.dense/1`) and offered. Pages read in tiles
  already, and other models' readings, are left. Returns how many pages.
  """
  def retile_cut_off do
    # Only readings that may be cut off (said so, or as many tokens as the
    # smallest limit), and no text: the whole table's readings with their
    # pages are more than the coordinator's memory.
    least = @tileable |> Map.values() |> Enum.min()

    pages =
      from(c in Contribution,
        join: p in Page,
        on: p.id == c.page_id,
        where: c.status == "accepted" and c.pipeline in ^Map.keys(@tileable),
        where:
          fragment("(?->>'truncated') = 'true'", c.provenance) or
            fragment(
              "CASE WHEN (?->>'new_tokens') ~ '^[0-9]{1,9}$' THEN (?->>'new_tokens')::int ELSE 0 END >= ?",
              c.provenance,
              c.provenance,
              ^least
            ),
        where:
          is_nil(p.gold_text) and
            fragment("coalesce((?->>'dense')::boolean, false) = false", p.route),
        select:
          {%Contribution{id: c.id, pipeline: c.pipeline, provenance: c.provenance},
           %{id: p.id, route: p.route, item_id: p.item_id}}
      )
      |> Repo.all()
      |> Enum.filter(fn {c, _} -> cut_off?(c) end)

    Enum.each(pages, fn {c, p} ->
      now = NaiveDateTime.utc_now()

      Repo.transaction(fn ->
        Repo.update_all(where(Contribution, id: ^c.id),
          set: [status: "superseded", updated_at: now]
        )

        Repo.update_all(where(Page, id: ^p.id),
          set: [route: GlamScribe.PageRouter.dense(p.route), status: "offered", updated_at: now]
        )
      end)
    end)

    pages
    |> Enum.map(fn {_, p} -> p.item_id end)
    |> Enum.uniq()
    |> Enum.each(&Library.refresh_item_status/1)

    Logger.info("#{length(pages)} pages read cut off by the token limit offered again, in tiles")
    length(pages)
  end

  # Kept as a superseded reading (the evidence; it doesn't count toward the
  # page's replication, and unlike a rejected one doesn't keep its reader
  # from the page: it may be the only volunteer hosting the model). The page
  # is routed again to be read in tiles (`PageRouter.dense/1`) and goes
  # straight back to the queue.
  defp retile_reading(page, worker, attrs) do
    Logger.info("volunteer #{worker}: page #{page.id} ran out of tokens; reading it in tiles")

    c = insert_contribution(page, worker, Map.put(attrs, "status", "superseded"))

    from(p in Page, where: p.id == ^page.id)
    |> Repo.update_all(
      set: [route: GlamScribe.PageRouter.dense(page.route), leased_by: nil, lease_expires_at: nil]
    )

    settle(Repo.reload!(page))
    c
  end

  # Kept as a rejected reading (the evidence: worker, device, raw output),
  # which doesn't count toward the page's replication and keeps its reader
  # from leasing the page again; the page goes straight back to the queue.
  # no letter or digit once cleaned, or (from the raw output, before
  # cleaning) stuck on one token from the first. A reading cut off by its
  # token limit wasn't cut as a loop (ocr.js says `truncated` only then),
  # so its token count tells nothing of the kind.
  defp degenerate_reading?(attrs) do
    GlamScribe.Quality.degenerate?(attrs["text"]) or
      stuck_reading?(attrs["raw_output"] || attrs["text"], attrs["provenance"])
  end

  defp stuck_reading?(raw, prov) do
    prov = prov || %{}
    prov["truncated"] != true and GlamScribe.Quality.stuck?(raw, prov["new_tokens"])
  end

  @doc """
  Pages finished with a reading stuck on one token from the first
  (`GlamScribe.Quality.stuck?/2`), accepted before `submit/4` turned such
  readings away: the reading is rejected (its reader won't get the page
  again) and the page offered to other volunteers. A page that has turned
  away `degenerate_retries/0` readings already is left. Returns how many
  pages.
  """
  def reoffer_stuck do
    # only readings long enough to be stuck (their raw output isn't loaded
    # for the rest)
    candidates =
      from(c in Contribution,
        join: p in Page,
        on: p.id == c.page_id,
        where:
          c.status == "accepted" and p.status == "done" and is_nil(p.gold_text) and
            fragment(
              "CASE WHEN (?->>'new_tokens') ~ '^[0-9]{1,9}$' THEN (?->>'new_tokens')::int ELSE 0 END >= 1024",
              c.provenance,
              c.provenance
            ),
        select: c
      )
      |> Repo.all()
      |> Enum.filter(&stuck_reading?(Contribution.raw(&1), &1.provenance))

    reoffered =
      Enum.flat_map(candidates, fn c ->
        {:ok, item_id} =
          Repo.transaction(fn ->
            page = Repo.one(from p in Page, where: p.id == ^c.page_id, lock: "FOR UPDATE")

            rejected =
              Repo.aggregate(
                from(r in Contribution,
                  where: r.page_id == ^c.page_id and r.status == "rejected"
                ),
                :count
              )

            if page.status == "done" and rejected < degenerate_retries() do
              Logger.warning(
                "volunteer #{c.worker}: stuck reading of page #{page.id} " <>
                  "(#{inspect(String.slice(c.text, 0, 20))}) rejected; offered again"
              )

              from(r in Contribution, where: r.id == ^c.id)
              |> Repo.update_all(set: [status: "rejected", updated_at: NaiveDateTime.utc_now()])

              resettle(page)
              page.item_id
            end
          end)

        List.wrap(item_id)
      end)

    reoffered |> Enum.uniq() |> Enum.each(&Library.refresh_item_status/1)
    Logger.info("#{length(reoffered)} pages with a stuck reading offered again")
    length(reoffered)
  end

  @doc """
  Readings stored before a cleanup fix, prepared again from their raw
  output (`prepare/2`: the text and the model's blocks): Chandra's HTML
  tables, whose cells came out a line each when the HTML had a `<td>` a
  line (`GlamScribe.HtmlText.rows_on_one_line/1`). Only readings whose
  text changes are updated, and the page with them when it shows that
  reading. Returns how many readings.
  """
  def reclean_tables do
    from(c in Contribution,
      where:
        like(c.pipeline, "browser-chandra%") and not is_nil(c.raw_gz) and
          c.status in ["accepted", "submitted", "disputed"] and like(c.text, "%|%"),
      order_by: c.id,
      select: c.id
    )
    |> Repo.all()
    |> Enum.chunk_every(200)
    |> Enum.map(fn ids ->
      from(c in Contribution, where: c.id in ^ids, preload: :page)
      |> Repo.all()
      |> Enum.count(&reclean/1)
    end)
    |> Enum.sum()
    |> tap(&Logger.info("#{&1} readings cleaned again from their raw output"))
  end

  defp reclean(%Contribution{page: page} = c) do
    layout = Enum.reject(c.regions || [], &(&1["source"] == "model"))

    attrs =
      prepare(
        %{"text" => Contribution.raw(c), "pipeline" => c.pipeline, "regions" => layout},
        page
      )

    if attrs["text"] == c.text do
      false
    else
      Repo.transaction(fn ->
        Repo.update_all(where(Contribution, id: ^c.id),
          set: [
            text: attrs["text"],
            regions: attrs["regions"],
            updated_at: NaiveDateTime.utc_now()
          ]
        )

        # the page shows this reading
        Repo.update_all(
          from(p in Page,
            where:
              p.id == ^page.id and p.status == "done" and p.text == ^c.text and
                fragment("?->>'worker'", p.stats) == ^c.worker
          ),
          set: [
            text: attrs["text"],
            regions: attrs["regions"],
            updated_at: NaiveDateTime.utc_now()
          ]
        )
      end)

      true
    end
  end

  defp reject_reading(page, worker, attrs) do
    Logger.warning(
      "volunteer #{worker}: degenerate reading of page #{page.id} " <>
        "(#{inspect(String.slice(attrs["text"], 0, 20))}) rejected"
    )

    c = insert_contribution(page, worker, Map.put(attrs, "status", "rejected"))

    from(p in Page, where: p.id == ^page.id)
    |> Repo.update_all(set: [leased_by: nil, lease_expires_at: nil])

    settle(Repo.reload!(page))
    c
  end

  # A validated submission as it's stored: cleaned (`clean/1`), with the
  # blocks the model reported placed on the page as regions, next to the
  # layout model's (`GlamScribe.ModelBlocks`), and the raw output kept
  # (`insert_contribution/3`). Only the coordinator marks a region as the
  # model's ("source").
  defp prepare(attrs, page) do
    raw = attrs["text"]
    attrs = clean(attrs)
    layout = Enum.map(attrs["regions"] || [], &Map.delete(&1, "source"))

    regions =
      case GlamScribe.ModelBlocks.regions(attrs["pipeline"], raw, page) do
        [] ->
          layout

        blocks ->
          blocks = Enum.take(blocks, GlamScribe.Volunteer.Submission.max_regions())

          Enum.take(layout, GlamScribe.Volunteer.Submission.max_regions() - length(blocks)) ++
            blocks
      end

    attrs |> Map.put("regions", regions) |> Map.put("raw_output", raw)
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
    do: %{attrs | "text" => cleaner(p).(t)}

  defp clean_text(attrs), do: attrs

  # region mode: each region carries its own reading, which needs the same cleanup
  defp clean_region_texts(%{"pipeline" => p, "regions" => rs} = attrs) when is_list(rs) do
    f = cleaner(p)

    rs =
      Enum.map(rs, fn
        %{"text" => t} = r when is_binary(t) -> %{r | "text" => f.(t)}
        r -> r
      end)

    %{attrs | "regions" => rs}
  end

  defp clean_region_texts(attrs), do: attrs

  # the model family's cleanup, then a runaway repetition cut to one
  # occurrence, as PageProcessor does with a reading Quality flags. Not on
  # text past any real reading (8192 tokens, ~30k characters): no regex over
  # an untrusted 200k, which the scorer refuses as too long anyway
  @trim_max_bytes 100_000
  defp cleaner(p) do
    f = text_cleaner(p)

    fn t ->
      t = f.(t)

      if byte_size(t) <= @trim_max_bytes and GlamScribe.Quality.repetitive?(t),
        do: GlamScribe.PageProcessor.trim_repetition(t),
        else: t
    end
  end

  # what PageProcessor's postprocess does for the same model family
  # (LightOnOCR-3 read with the prompt "grounding" boxes its blocks:
  # GlamScribe.ModelBlocks)
  defp text_cleaner("browser-lighton" <> _),
    do:
      &(&1
        |> GlamScribe.ModelBlocks.lighton_text()
        |> GlamScribe.HtmlText.strip_figure_descriptions())

  # Chandra answers in HTML
  defp text_cleaner("browser-chandra" <> _), do: &GlamScribe.HtmlText.to_text/1
  # Nemotron Parse sends its raw tagged blocks
  defp text_cleaner("browser-nemotron"), do: &GlamScribe.PageProcessor.nemotron_text/1
  defp text_cleaner(_), do: & &1

  @doc """
  Regions from volunteers are untrusted: best-effort cleanup with the rules
  of `GlamScribe.Volunteer.Region` (see `GlamScribe.PageData.sanitize_regions/1`):
  at most 500 regions with a four-number `bbox` and a short string `label`,
  typed fields only. (`submit/4` rejects malformed submissions outright.)
  """
  defdelegate clean_regions(regions), to: GlamScribe.PageData, as: :sanitize_regions

  # Score against the known text; never touches the page's own OCR.
  defp score_gold(page, worker, attrs, scores) do
    cer = cer(scores, page.gold_text, attrs["text"], :gold)

    c =
      insert_contribution(
        page,
        worker,
        Map.merge(attrs, %{"status" => "gold", "agreement_cer" => cer})
      )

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
  Create hidden gold pages from eval pages with ground truth: by default
  the eval pages designated as gold (`GlamScribe.Evals.gold_pages/0`, whose
  answers the public eval pages don't show). Reuses the real item/page when
  it's already in the library (so gold units look like any other page);
  otherwise creates a hidden item (status "gold").
  """
  def import_gold(eval_pages \\ GlamScribe.Evals.gold_pages()) do
    for ep <- eval_pages, is_binary(ep[:ground_truth]) and ep.ground_truth != "", reduce: 0 do
      n ->
        item =
          Repo.get(GlamScribe.Library.Item, ep.manifest_id) ||
            Repo.insert!(%GlamScribe.Library.Item{
              id: ep.manifest_id,
              label: "gold",
              manifest_url: GlamScribe.IIIF.manifest_url(ep.manifest_id),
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
    hints = GlamScribe.Evals.hints(ep.category)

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
  def settle(%Page{} = page, scores \\ %{}) do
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
        # bounded: readings are untrusted and may be long
        cers = Enum.map(rest, &cer(scores, first.text, &1.text))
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
        winner.provenance
        |> GlamScribe.PageData.sanitize_provenance()
        |> Map.merge(%{
          "worker" => winner.worker,
          "contributions" => length(others) + 1,
          # the route the page was leased under, not what the worker echoed
          "route" => public_route(page.route)
        })
    })
    # (an empty reading stays "", as on a page routed to none; a cast would
    # make it nil)
    |> Ecto.Changeset.put_change(:text, winner.text)
    |> Repo.update!()
  end

  @doc """
  Make pages of an item available to volunteers (`replication` copies
  each). `pages` limits it to those canvas indexes.

  Items on `auto` (or no pipeline) are sorted by volunteers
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

    case Repo.get(GlamScribe.Library.Item, item_id) do
      %{pipeline: p} when is_binary(p) and p != "auto" ->
        # volunteers read in browsers only: a model picked before that is
        # read by its browser copy
        p = GlamScribe.RoutingPolicy.browser_copy(p)
        route = %{"pipeline" => p, "reason" => "chosen for this item", "routed_by" => "operator"}

        # a browser pipeline reads the way the routing table has it read
        route =
          case GlamScribe.RoutingPolicy.usual_read(p) do
            nil -> route
            read -> Map.put(route, "read", read)
          end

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
    |> Repo.update_all(set: [status: "queued", route: nil, route_proposal: nil])

    offer_item(item_id, replication)
  end

  @doc """
  Suspend a self-registered volunteer whose gold readings show they aren't
  reading the pages (mean gold CER above `flag_cer/0` over at least
  `flag_min_gold/0` gold pages), and roll back everything they contributed
  (`rollback_worker/1`), so their pages go back in the queue. Runs after
  each gold reading. Admin-issued and configured tokens are never
  auto-flagged; an admin can unsuspend. Returns `{:flagged, rollback}` or
  `:ok`.
  """
  def auto_flag(worker) do
    with %{gold_pages: n, mean_cer: cer} when is_number(cer) <- gold_stats(worker),
         true <- n >= flag_min_gold() and cer > flag_cer(),
         %Account{admin_issued: false, suspended_at: nil} = a <-
           Repo.get_by(Account, name: worker) do
      cer = Float.round(cer, 3)
      Logger.warning("volunteer #{worker} auto-flagged: mean gold CER #{cer} over #{n} pages")
      {:ok, _} = suspend_account(a.id, "auto: mean gold CER #{cer} over #{n} gold pages")
      {:ok, rollback} = rollback_worker(worker)
      {:flagged, rollback}
    else
      _ -> :ok
    end
  end

  defp gold_stats(worker) do
    Repo.one(
      from c in Contribution,
        where: c.worker == ^worker and c.status == "gold" and not is_nil(c.agreement_cer),
        select: %{gold_pages: count(c.id), mean_cer: avg(c.agreement_cer)}
    )
  end

  @doc """
  Undo everything `worker` contributed (an admin action, e.g. after
  suspending a vandal). Their live readings (`submitted`, `accepted`,
  `disputed`) become `rejected`, and every volunteer page they took part in
  is settled again from the readings that remain: the page goes back to
  `offered` with its text cleared, and is accepted again at once only if
  the remaining readings still meet its replication and agree (e.g. another
  trusted reading). Pages re-read since by our own pipeline, and hidden
  gold pages, are left alone.

  Their routing is undone too: open pages they routed are unrouted (readings
  made under that route are superseded), pages they finished as `none` are
  offered again, and their pending `none` proposals are dropped.

  Returns `{:ok, %{readings: n, pages: n, routes: n}}`.
  """
  def rollback_worker(worker) when is_binary(worker) do
    Repo.transaction(fn ->
      readings =
        Repo.all(
          from c in Contribution,
            where: c.worker == ^worker and c.status in ["submitted", "accepted", "disputed"],
            select: {c.id, c.page_id}
        )

      ids = Enum.map(readings, &elem(&1, 0))
      page_ids = readings |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

      from(c in Contribution, where: c.id in ^ids) |> Repo.update_all(set: [status: "rejected"])

      pages =
        Repo.all(from p in Page, where: p.id in ^page_ids, lock: "FOR UPDATE")
        |> Enum.filter(&volunteer_page?/1)

      Enum.each(pages, &resettle/1)

      routed =
        Repo.all(
          from p in Page,
            where:
              route_field(p.route, "routed_by") == ^worker or
                route_field(p.route, "proposed_by") == ^worker,
            where:
              (p.status in @workable or p.status == "disputed" or
                 (p.status == "done" and p.pipeline == "volunteer:none")) and
                is_nil(p.gold_text),
            lock: "FOR UPDATE"
        )

      Enum.each(routed, &unroute/1)

      from(p in Page, where: route_field(p.route_proposal, "routed_by") == ^worker)
      |> Repo.update_all(set: [route_proposal: nil])

      (pages ++ routed)
      |> Enum.map(& &1.item_id)
      |> Enum.uniq()
      |> Enum.each(&Library.refresh_item_status/1)

      %{readings: length(ids), pages: length(pages), routes: length(routed)}
    end)
  end

  # pages whose text (if any) came from volunteers, and open volunteer work
  defp volunteer_page?(%Page{gold_text: g}) when is_binary(g), do: false
  defp volunteer_page?(%Page{status: s}) when s in ["offered", "leased", "disputed"], do: true
  defp volunteer_page?(%Page{status: "done", pipeline: "volunteer:" <> _}), do: true
  defp volunteer_page?(_), do: false

  # start the page's decision over from its remaining readings
  defp resettle(%Page{} = page) do
    from(c in Contribution,
      where: c.page_id == ^page.id and c.status in ["accepted", "disputed"]
    )
    |> Repo.update_all(set: [status: "submitted", agreement_cer: nil])

    page
    |> Ecto.Changeset.change(
      status: "offered",
      text: nil,
      regions: [],
      pipeline: nil,
      stats: %{},
      error: nil,
      leased_by: nil,
      lease_expires_at: nil
    )
    |> Repo.update!()
    |> settle()
  end

  defp unroute(%Page{} = page) do
    from(c in Contribution,
      where: c.page_id == ^page.id and c.status in ["submitted", "disputed"]
    )
    |> Repo.update_all(set: [status: "superseded"])

    page
    |> Ecto.Changeset.change(
      status: "offered",
      route: nil,
      route_proposal: nil,
      text: nil,
      regions: [],
      pipeline: nil,
      stats: %{},
      error: nil,
      leased_by: nil,
      lease_expires_at: nil
    )
    |> Repo.update!()
  end
end
