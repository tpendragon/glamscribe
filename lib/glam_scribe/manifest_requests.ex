defmodule GlamScribe.ManifestRequests do
  @moduledoc """
  The public's requests to queue a manifest from another institution.

  Anyone may ask (`create/2`, from `/request`): the URL must be `https` on a
  public website (`GlamScribe.Institutions.validate_request_url/1`). A request
  for a domain we haven't approved waits (`"pending"`), and nothing is
  fetched from it, until an admin approves the domain
  (`GlamScribe.Institutions.approve/2`, which enqueues its requests). A
  request for an approved domain is enqueued at once.

  The ingest job (`GlamScribe.Workers.IngestRequest`, `ingest/1`) reads the
  manifest through the normal IIIF path, with redirects followed only to
  URLs that pass the same checks on the same domain, each host resolving
  only to public addresses (`GlamScribe.PublicAddress.public_host?/2`), and creates the item
  (`GlamScribe.Library.ingest_manifest/2`). A manifest whose item already
  exists only links the request to it: requests never re-offer or reset an
  existing item's pages.

  A link to a IIIF Collection (a library's collection, or a work in several
  volumes) becomes a `"collection"` request (`label` its title): each
  manifest or collection it lists is requested on its own, a child request
  (`parent_id`) that goes through the same checks and waits for its own
  domain's approval, 5 s apart. Its items are labelled with the
  collection's title in front (`GlamScribe.Library.volume_label/2`), as an
  admin's multi-volume ingest does. A collection that lists manifests is
  also a collection in the library (`collect/2`, kind `"iiif"`, as
  digital-collections.princeton.edu's are): its items join it as they're
  read in, and its progress follows its members' (`Collections.tally/1`).
  One that only lists other collections (a library's whole site) isn't:
  each of those is. Collections nest at most 3 deep,
  and one may list at most `:max_collection_members` (default 10,000).

  Limits (`config :glam_scribe, GlamScribe.ManifestRequests`):
  `:per_ip_per_hour` (default 10) new requests per client address (or
  `:trusted_per_hour`, default 500, per admin-issued token: the API's
  `:trusted` option; or `:viewer_per_origin_per_hour`, default 100, per
  website whose viewer asked for annotations we don't have:
  `GlamScribe.ViewerDemand`, the `:viewer` option), and `:pending_per_domain` (default 50) requests
  waiting on a domain nobody has approved yet. Asking again for a URL that is already waiting returns the
  existing request.
  """

  import Ecto.Query
  require Logger
  alias Ecto.Changeset
  alias GlamScribe.{Collections, IIIF, Institutions, Library, PublicAddress, RateLimiter, Repo}
  alias GlamScribe.Library.{Collection, Institution, Item, ManifestRequest}

  @hour_ms 3_600_000

  def config, do: Application.get_env(:glam_scribe, __MODULE__, [])
  def per_ip_per_hour, do: Keyword.get(config(), :per_ip_per_hour, 10)
  def pending_per_domain, do: Keyword.get(config(), :pending_per_domain, 50)
  def trusted_per_hour, do: Keyword.get(config(), :trusted_per_hour, 500)
  def viewer_per_origin_per_hour, do: Keyword.get(config(), :viewer_per_origin_per_hour, 100)
  def max_collection_members, do: Keyword.get(config(), :max_collection_members, 10_000)

  # between the ingest jobs of a collection's members (each fetch also waits
  # for the host's slot, `GlamScribe.HostThrottle`)
  @child_spacing_s 5
  # a collection's members' members' ... : the top request is depth 0
  @max_depth 3

  @doc "An empty request changeset, for the form."
  def change(attrs \\ %{}), do: ManifestRequest.changeset(%ManifestRequest{}, attrs)

  @doc """
  Record a request (`%{"url", "note", "email"}`). Options: `:ip` (the
  client's address, for the per-IP limit; stored only as an HMAC),
  `:trusted` (the name on an admin-issued token: its own, larger limit
  instead of the address's), `:viewer` (the origin of the website whose
  viewer asked: that site's limit instead of the address's), `:now` (ms,
  tests).

  Returns `{:ok, request}` (a new request, or the one already waiting for
  the same URL), `{:error, changeset}` (the URL's problems are errors on
  `:url`), or `{:error, {:rate_limited, retry_after_seconds}}`.
  """
  def create(attrs, opts \\ []) do
    ip = Keyword.get(opts, :ip) || "unknown"
    now_ms = Keyword.get_lazy(opts, :now, &RateLimiter.now_ms/0)
    limit = rate_limit(ip, opts[:trusted], opts[:viewer])
    cs = change(attrs)

    with {:ok, _} <- Changeset.apply_action(cs, :insert),
         {:ok, checked} <- check_url(cs),
         :ok <- check_rate(limit, now_ms),
         {:ok, inst} <- check_institution(cs, checked.domain) do
      cond do
        req = Repo.get_by(ManifestRequest, url: checked.url, status: "pending") ->
          {:ok, Repo.preload(req, [:institution, :item, :parent])}

        item = Repo.get_by(Item, manifest_url: checked.url) ->
          insert(cs, checked.url, inst, ip, limit, now_ms,
            status: "queued",
            item_id: item.id
          )

        inst.status == "pending" and pending_count(inst) >= pending_per_domain() ->
          {:error,
           url_error(
             cs,
             "We already have many requests waiting for #{inst.domain}. Please try again after we've reviewed them."
           )}

        true ->
          with {:ok, req} <- insert(cs, checked.url, inst, ip, limit, now_ms, []) do
            if inst.status == "approved", do: enqueue(req)
            {:ok, req}
          end
      end
    end
  end

  defp check_url(cs) do
    case Institutions.validate_request_url(Changeset.get_field(cs, :url)) do
      {:ok, checked} -> {:ok, checked}
      {:error, reason} -> {:error, url_error(cs, Institutions.error_message(reason))}
    end
  end

  # {key, per hour}: per trusted token, per viewer's website, or per address
  defp rate_limit(_ip, name, _viewer) when is_binary(name),
    do: {{:manifest_request_token, name}, trusted_per_hour()}

  defp rate_limit(_ip, nil, origin) when is_binary(origin),
    do: {{:manifest_request_viewer, origin}, viewer_per_origin_per_hour()}

  defp rate_limit(ip, nil, nil), do: {{:manifest_request, ip}, per_ip_per_hour()}

  defp check_rate({key, per_hour}, now_ms) do
    case RateLimiter.check(key, per_hour, @hour_ms, now_ms) do
      :ok -> :ok
      {:error, ms} -> {:error, {:rate_limited, RateLimiter.retry_after_seconds(ms)}}
    end
  end

  defp check_institution(cs, domain) do
    case Institutions.ensure_requested(domain) do
      %Institution{status: "rejected"} ->
        {:error,
         url_error(cs, "Sorry, we aren't accepting requests for #{domain} at the moment.")}

      inst ->
        {:ok, inst}
    end
  end

  defp url_error(cs, msg), do: %{Changeset.add_error(cs, :url, msg) | action: :insert}

  defp insert(cs, url, inst, ip, {key, per_hour}, now_ms, fields) do
    {:ok, req} =
      cs
      |> Changeset.put_change(:url, url)
      |> Changeset.change(
        [
          public_id: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
          institution_id: inst.id,
          ip_hash: ip_hash(ip)
        ] ++ fields
      )
      |> Repo.insert()

    # only requests we keep count toward the hourly limit
    RateLimiter.hit(key, per_hour, @hour_ms, now_ms)
    {:ok, Repo.preload(req, [:institution, :item, :parent])}
  end

  defp pending_count(inst),
    do:
      Repo.one(
        from r in ManifestRequest,
          where: r.institution_id == ^inst.id and r.status == "pending",
          select: count()
      )

  @doc false
  # an HMAC of the address (keyed with the endpoint's secret): requests from
  # one address can be grouped for abuse review without storing it
  def ip_hash(ip) do
    secret =
      Application.get_env(:glam_scribe, GlamScribeWeb.Endpoint, [])[:secret_key_base] || "ocr"

    :crypto.mac(:hmac, :sha256, secret, ip) |> Base.encode16(case: :lower) |> binary_part(0, 32)
  end

  # ---- reading ------------------------------------------------------------------

  @doc """
  A request by its public id (with institution, item and the collection
  it's a member of); `Ecto.NoResultsError` if unknown.
  """
  def get_by_public_id!(public_id) when is_binary(public_id) do
    ManifestRequest
    |> Repo.get_by!(public_id: public_id)
    |> Repo.preload([:institution, :item, :parent, :collection])
  end

  @doc "A request by its public id (as `get_by_public_id!/1`), or nil."
  def get_by_public_id(public_id) when is_binary(public_id) do
    case Repo.get_by(ManifestRequest, public_id: public_id) do
      nil -> nil
      req -> Repo.preload(req, [:institution, :item, :parent, :collection])
    end
  end

  @doc "A request by id (with institution and item), or nil."
  def get(id), do: ManifestRequest |> Repo.get(id) |> Repo.preload([:institution, :item, :parent])

  @doc """
  The newest requests (any status) that people sent, with institution and
  item: a collection's members aren't listed (`child_counts/1`).
  """
  def list_recent(limit \\ 50) do
    Repo.all(
      from r in ManifestRequest,
        where: is_nil(r.parent_id),
        order_by: [desc: r.id],
        limit: ^limit,
        preload: [:institution, :item, :parent]
    )
  end

  @doc """
  How many of each collection request's members are in each status:
  `%{request_id => %{status => count}}` for `ids`.
  """
  def child_counts(ids) do
    from(r in ManifestRequest,
      where: r.parent_id in ^ids,
      group_by: [r.parent_id, r.status],
      select: {r.parent_id, r.status, count()}
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn {parent, status, n}, acc ->
      Map.update(acc, parent, %{status => n}, &Map.put(&1, status, n))
    end)
  end

  @doc "A collection request's first `limit` members, in its order, with their items."
  def list_children(%ManifestRequest{id: id}, limit \\ 200) do
    Repo.all(
      from r in ManifestRequest,
        where: r.parent_id == ^id,
        order_by: r.id,
        limit: ^limit,
        preload: [:item]
    )
  end

  # ---- decisions ------------------------------------------------------------------

  @doc "Reject one pending request (an admin). Other statuses are left alone."
  def reject(%ManifestRequest{status: "pending"} = req, by) do
    with {:ok, req} <-
           req |> Changeset.change(status: "rejected", decided_by: by) |> Repo.update() do
      member_done(req)
      {:ok, req}
    end
  end

  def reject(%ManifestRequest{} = req, _by), do: {:error, {:not_pending, req.status}}

  # between fetches from one library when its waiting requests go at once
  # (Harvard answered 403 to the third of ten back-to-back fetches)
  @spacing_s 20

  @doc """
  Enqueue the ingest job for every pending request of an (approved)
  institution, `#{@spacing_s}` s apart so a library isn't sent them all at once.
  """
  def enqueue_pending(%Institution{id: id}) do
    from(r in ManifestRequest,
      where: r.institution_id == ^id and r.status == "pending",
      order_by: r.id
    )
    |> Repo.all()
    |> Enum.with_index()
    |> Enum.each(fn {req, i} -> enqueue(req, schedule_in: i * @spacing_s) end)
  end

  @doc "Enqueue the ingest job for a request (`opts`: Oban job options)."
  def enqueue(%ManifestRequest{id: id}, opts \\ []) do
    %{request_id: id} |> GlamScribe.Workers.IngestRequest.new(opts) |> Oban.insert!()
  end

  @doc """
  Try a failed request again (an admin): it's pending and enqueued as if new.
  Other statuses are left alone.
  """
  def retry(%ManifestRequest{status: "failed"} = req) do
    req = req |> Changeset.change(status: "pending", error: nil) |> Repo.update!()
    enqueue(req)
    member_done(req)
    {:ok, req}
  end

  def retry(%ManifestRequest{} = req), do: {:error, {:not_failed, req.status}}

  @doc """
  Try a collection request's failed members again (an admin), spaced like
  the first time: `{:ok, count}`.
  """
  def retry_failed_children(%ManifestRequest{id: id}) do
    failed =
      Repo.all(
        from r in ManifestRequest,
          where: r.parent_id == ^id and r.status == "failed",
          order_by: r.id
      )

    for {req, i} <- Enum.with_index(failed) do
      req |> Changeset.change(status: "pending", error: nil) |> Repo.update!()
      enqueue(req, schedule_in: i * @child_spacing_s)
    end

    with [req | _] <- failed, do: member_done(req)
    {:ok, length(failed)}
  end

  # ---- ingest ----------------------------------------------------------------------

  @doc """
  Ingest a pending request whose institution is approved: `{:ok, request}`
  (queued, or failed with `error` set when the manifest couldn't be read),
  or `{:error, :not_approved}` (nothing fetched). A request that isn't
  pending any more is returned unchanged.

  A library that's busy or asking us to slow down (`busy?/1`: 403, 429, 5xx,
  a timeout) is worth asking again: unless `final: true` (the default; the
  job passes `false` until its last attempt) the request stays pending, its
  `error` says we'll try again, and the result is `{:error, {:busy,
  reason}}`.

  `:max_members` (tests) overrides `max_collection_members/0`. `:resolve`
  (tests) looks hosts up instead of DNS
  (`GlamScribe.PublicAddress.resolve/1`; `config :glam_scribe, :request_resolve`).
  """
  def ingest(%ManifestRequest{} = req, opts \\ []) do
    req = Repo.preload(req, [:institution, :item, :parent], force: true)

    cond do
      req.status != "pending" ->
        {:ok, req}

      req.institution.status != "approved" ->
        {:error, :not_approved}

      item = Repo.get_by(Item, manifest_url: req.url) ->
        queued(req, item)

      true ->
        resolve =
          opts[:resolve] ||
            Application.get_env(:glam_scribe, :request_resolve, &PublicAddress.resolve/1)

        max = opts[:max_members] || max_collection_members()
        fetch_and_ingest(req, Keyword.get(opts, :final, true), resolve, max)
    end
  end

  defp fetch_and_ingest(req, final?, resolve, max) do
    case fetch(req.url, req.institution.domain, resolve) do
      {:ok, m} ->
        case Repo.get(Item, m.id) do
          # the same item under another URL: link, don't touch it
          %Item{} = item ->
            queued(req, item)

          nil ->
            work = req.parent && req.parent.label
            m = %{m | label: Library.volume_label(m.label, work)}
            {:ok, item} = Library.ingest_manifest(m, institution: req.institution)
            queued(req, item)
        end

      {:error, {:multi_volume, collection}} ->
        expand(req, collection, max)

      {:error, reason} ->
        if busy?(reason) and not final? do
          Logger.info("manifest request #{req.id}: will retry after #{inspect(reason)}")

          req
          |> Changeset.change(error: describe(reason) <> " We'll try again shortly.")
          |> Repo.update!()

          {:error, {:busy, reason}}
        else
          Logger.info("manifest request #{req.id} failed: #{inspect(reason)}")
          failed(req, describe(reason))
        end
    end
  rescue
    # JSON that isn't a manifest we can read
    e ->
      Logger.warning("manifest request #{req.id} crashed: #{Exception.message(e)}")
      failed(req, describe(:not_a_manifest))
  end

  @doc """
  A failure worth trying again later: the library refusing for now (403,
  429; Harvard's answer to too many requests), failing (5xx) or slow.

      iex> GlamScribe.ManifestRequests.busy?({:http, 429})
      true
      iex> GlamScribe.ManifestRequests.busy?({:http, 404})
      false
  """
  def busy?({:http, s}) when s in [403, 408, 425, 429] or s >= 500, do: true
  def busy?(:timeout), do: true
  def busy?(%Req.TransportError{}), do: true
  def busy?(_), do: false

  @max_redirects 3

  # the manifest, following redirects only to URLs that pass the request
  # checks on the same domain (so an approved host can't point us anywhere),
  # each host resolving only to public addresses (so a name pointed at our
  # own network can't either)
  defp fetch(url, domain, resolve, hops \\ 0) do
    case Institutions.validate_request_url(url) do
      {:ok, %{url: url, domain: ^domain, host: host}} ->
        if PublicAddress.public_host?(host, resolve),
          do: fetch_public(url, domain, resolve, hops),
          else: {:error, {:not_public, host}}

      _ ->
        {:error, {:off_domain, url}}
    end
  end

  defp fetch_public(url, domain, resolve, hops) do
    case IIIF.fetch_manifest(url, redirect: false) do
      {:error, {:redirect, location}} when hops < @max_redirects ->
        fetch(url |> URI.merge(location) |> URI.to_string(), domain, resolve, hops + 1)

      {:error, {:redirect, _}} ->
        {:error, :too_many_redirects}

      other ->
        other
    end
  end

  # a IIIF Collection: request each member on its own
  defp expand(req, %{label: label, volumes: volumes, collections: collections}, max) do
    urls = Enum.uniq(volumes ++ collections)

    cond do
      depth(%{req | label: label}) >= @max_depth ->
        failed(req, describe(:too_deep))

      length(urls) > max ->
        failed(req, describe({:too_many, length(urls), max}))

      true ->
        {:ok, n} = Repo.transaction(fn -> request_members(req, urls) end)
        Logger.info("manifest request #{req.id}: a collection of #{length(urls)}; #{n} requested")

        req =
          req
          |> Changeset.change(status: "collection", label: label, error: nil)
          |> Repo.update!()

        collect(req, volumes != [])
        {:ok, Repo.preload(Repo.reload!(req), [:institution, :item, :parent, :collection])}
    end
  end

  # (a collection's next page, of its title, is no level deeper)
  defp depth(%ManifestRequest{parent_id: nil}), do: 0

  defp depth(%ManifestRequest{parent_id: id} = req) do
    parent = Repo.get!(ManifestRequest, id)
    if(page?(req, parent), do: 0, else: 1) + depth(parent)
  end

  defp page?(%ManifestRequest{label: label}, %ManifestRequest{label: label})
       when is_binary(label),
       do: true

  defp page?(_req, _parent), do: false

  # the members that pass the request checks (a collection's own links are
  # often http: asked for over https), each in its domain's institution;
  # none for a rejected domain or a link already waiting. Returns how many
  # were requested.
  defp request_members(req, urls) do
    {_insts, _scheduled, n} =
      for url <- urls,
          {:ok, checked} <- [Institutions.validate_request_url(https(url))],
          reduce: {%{}, 0, 0} do
        {insts, scheduled, n} ->
          inst = insts[checked.domain] || Institutions.ensure_requested(checked.domain)
          insts = Map.put(insts, checked.domain, inst)

          case request_member(req, checked.url, inst, scheduled) do
            :skipped -> {insts, scheduled, n}
            :queued -> {insts, scheduled, n + 1}
            :enqueued -> {insts, scheduled + 1, n + 1}
          end
      end

    n
  end

  defp request_member(_req, _url, %Institution{status: "rejected"}, _scheduled), do: :skipped

  defp request_member(req, url, inst, scheduled) do
    fields = [
      public_id: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
      url: url,
      institution_id: inst.id,
      ip_hash: req.ip_hash,
      parent_id: req.id
    ]

    cond do
      Repo.exists?(from r in ManifestRequest, where: r.url == ^url and r.status == "pending") ->
        :skipped

      item = Repo.get_by(Item, manifest_url: url) ->
        Repo.insert!(struct(ManifestRequest, fields ++ [status: "queued", item_id: item.id]))
        :queued

      true ->
        child = Repo.insert!(struct(ManifestRequest, fields))

        if inst.status == "approved" do
          enqueue(child, schedule_in: scheduled * @child_spacing_s)
          :enqueued
        else
          :queued
        end
    end
  end

  # (and a link copied out of HTML, as Northwestern's next pages are, with
  # its ampersands unescaped)
  defp https(url), do: url |> String.replace("&amp;", "&") |> to_https()

  defp to_https("http://" <> rest), do: "https://" <> rest
  defp to_https(url), do: url

  defp queued(req, item) do
    req =
      req
      |> Changeset.change(status: "queued", item_id: item.id, error: nil)
      |> Repo.update!()

    member_done(req)
    {:ok, Repo.preload(req, [:institution, :item, :parent], force: true)}
  end

  defp failed(req, msg) do
    req = req |> Changeset.change(status: "failed", error: msg) |> Repo.update!()
    member_done(req)
    {:ok, req}
  end

  # a collection's member settled (or back to waiting): its item joins the
  # collection, whose counts follow
  defp member_done(%ManifestRequest{parent_id: nil}), do: :ok

  defp member_done(%ManifestRequest{parent_id: parent_id} = req) do
    case Repo.get(ManifestRequest, parent_id) |> Repo.preload(:collection) do
      %ManifestRequest{collection: %Collection{} = c} ->
        if req.item_id, do: Collections.add_items(c, [req.item_id])
        Collections.tally(c)
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Make a collection request's collection in the library (`Collections.for_iiif/2`)
  and gather its members' items in it: `{:ok, collection}`, or `:none` for
  one that lists only other collections (`manifests?` false; nil: any
  member that isn't a collection itself counts, for requests from before
  collections were made).
  """
  def collect(%ManifestRequest{status: "collection"} = req, manifests? \\ nil) do
    members = Repo.all(from r in ManifestRequest, where: r.parent_id == ^req.id)

    manifests? =
      if is_nil(manifests?),
        do: Enum.any?(members, &(&1.status != "collection")),
        else: manifests?

    if manifests? do
      c = page_of(req) || Collections.for_iiif(req.url, req.label)
      req |> Changeset.change(collection_id: c.id) |> Repo.update!()
      Collections.add_items(c, for(m <- members, m.item_id, do: m.item_id))
      {:ok, Collections.tally(c)}
    else
      :none
    end
  end

  # a collection served in pages (Northwestern's API) links each next page
  # as a collection of the same title: it's the same collection
  defp page_of(%ManifestRequest{parent_id: nil}), do: nil

  defp page_of(%ManifestRequest{parent_id: id, label: label}) do
    case Repo.get(ManifestRequest, id) |> Repo.preload(:collection) do
      %ManifestRequest{label: ^label, collection: %Collection{} = c} -> c
      _ -> nil
    end
  end

  @doc false
  def describe({:http, 404}),
    do: "The link doesn't lead to anything (the website said “not found”)."

  def describe({:http, s}), do: "The website answered with an error (HTTP #{s})."
  def describe(:not_a_manifest), do: "The link doesn't lead to a IIIF manifest."
  def describe(:too_large), do: "The manifest is too large for us to read."
  def describe(:timeout), do: "The website took too long to answer."
  def describe(:too_many_redirects), do: "The link redirects too many times."

  def describe(:too_deep),
    do: "The link leads to collections inside collections, too many levels deep for us."

  def describe({:too_many, n, max}),
    do:
      "The collection lists #{n} items, more than we take at once (#{max}). Please request its parts."

  def describe({:not_public, host}),
    do: "#{String.slice(host, 0, 200)} isn't a website on the public internet."

  def describe({:off_domain, url}),
    do:
      "The link redirects away from the institution's website (to #{String.slice(url, 0, 200)})."

  def describe(_), do: "We couldn't read the manifest from the website."
end
