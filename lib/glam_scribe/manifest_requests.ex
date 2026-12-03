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

  Limits (`config :glam_scribe, GlamScribe.ManifestRequests`):
  `:per_ip_per_hour` (default 10) new requests per client address (or
  `:trusted_per_hour`, default 500, per admin-issued token: the API's
  `:trusted` option), and `:pending_per_domain` (default 50) requests
  waiting on a domain nobody has approved yet. Asking again for a URL that is already waiting returns the
  existing request.
  """

  import Ecto.Query
  require Logger
  alias Ecto.Changeset
  alias GlamScribe.{IIIF, Institutions, Library, PublicAddress, RateLimiter, Repo}
  alias GlamScribe.Library.{Institution, Item, ManifestRequest}

  @hour_ms 3_600_000

  def config, do: Application.get_env(:glam_scribe, __MODULE__, [])
  def per_ip_per_hour, do: Keyword.get(config(), :per_ip_per_hour, 10)
  def pending_per_domain, do: Keyword.get(config(), :pending_per_domain, 50)
  def trusted_per_hour, do: Keyword.get(config(), :trusted_per_hour, 500)

  @doc "An empty request changeset, for the form."
  def change(attrs \\ %{}), do: ManifestRequest.changeset(%ManifestRequest{}, attrs)

  @doc """
  Record a request (`%{"url", "note", "email"}`). Options: `:ip` (the
  client's address, for the per-IP limit; stored only as an HMAC),
  `:trusted` (the name on an admin-issued token: its own, larger limit
  instead of the address's), `:now` (ms, tests).

  Returns `{:ok, request}` (a new request, or the one already waiting for
  the same URL), `{:error, changeset}` (the URL's problems are errors on
  `:url`), or `{:error, {:rate_limited, retry_after_seconds}}`.
  """
  def create(attrs, opts \\ []) do
    ip = Keyword.get(opts, :ip) || "unknown"
    now_ms = Keyword.get_lazy(opts, :now, &RateLimiter.now_ms/0)
    limit = rate_limit(ip, opts[:trusted])
    cs = change(attrs)

    with {:ok, _} <- Changeset.apply_action(cs, :insert),
         {:ok, checked} <- check_url(cs),
         :ok <- check_rate(limit, now_ms),
         {:ok, inst} <- check_institution(cs, checked.domain) do
      cond do
        req = Repo.get_by(ManifestRequest, url: checked.url, status: "pending") ->
          {:ok, Repo.preload(req, [:institution, :item])}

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

  # {key, per hour}: per address, or per trusted token
  defp rate_limit(ip, nil), do: {{:manifest_request, ip}, per_ip_per_hour()}

  defp rate_limit(_ip, name) when is_binary(name),
    do: {{:manifest_request_token, name}, trusted_per_hour()}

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
    {:ok, Repo.preload(req, [:institution, :item])}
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

  @doc "A request by its public id (with institution and item); `Ecto.NoResultsError` if unknown."
  def get_by_public_id!(public_id) when is_binary(public_id) do
    ManifestRequest
    |> Repo.get_by!(public_id: public_id)
    |> Repo.preload([:institution, :item])
  end

  @doc "A request by its public id (with institution and item), or nil."
  def get_by_public_id(public_id) when is_binary(public_id) do
    case Repo.get_by(ManifestRequest, public_id: public_id) do
      nil -> nil
      req -> Repo.preload(req, [:institution, :item])
    end
  end

  @doc "A request by id (with institution and item), or nil."
  def get(id), do: ManifestRequest |> Repo.get(id) |> Repo.preload([:institution, :item])

  @doc "The newest requests (any status), with institution and item."
  def list_recent(limit \\ 50) do
    Repo.all(
      from r in ManifestRequest,
        order_by: [desc: r.id],
        limit: ^limit,
        preload: [:institution, :item]
    )
  end

  # ---- decisions ------------------------------------------------------------------

  @doc "Reject one pending request (an admin). Other statuses are left alone."
  def reject(%ManifestRequest{status: "pending"} = req, by) do
    req |> Changeset.change(status: "rejected", decided_by: by) |> Repo.update()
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
    {:ok, req}
  end

  def retry(%ManifestRequest{} = req), do: {:error, {:not_failed, req.status}}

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

  `:resolve` (tests) looks hosts up instead of DNS
  (`GlamScribe.PublicAddress.resolve/1`; `config :glam_scribe, :request_resolve`).
  """
  def ingest(%ManifestRequest{} = req, opts \\ []) do
    req = Repo.preload(req, [:institution, :item], force: true)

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

        fetch_and_ingest(req, Keyword.get(opts, :final, true), resolve)
    end
  end

  defp fetch_and_ingest(req, final?, resolve) do
    case fetch(req.url, req.institution.domain, resolve) do
      {:ok, m} ->
        case Repo.get(Item, m.id) do
          # the same item under another URL: link, don't touch it
          %Item{} = item ->
            queued(req, item)

          nil ->
            {:ok, item} = Library.ingest_manifest(m, institution: req.institution)
            queued(req, item)
        end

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

  defp queued(req, item) do
    req
    |> Changeset.change(status: "queued", item_id: item.id, error: nil)
    |> Repo.update!()
    |> Repo.preload([:institution, :item], force: true)
    |> then(&{:ok, &1})
  end

  defp failed(req, msg) do
    req
    |> Changeset.change(status: "failed", error: msg)
    |> Repo.update!()
    |> then(&{:ok, &1})
  end

  @doc false
  def describe({:http, 404}),
    do: "The link doesn't lead to anything (the website said “not found”)."

  def describe({:http, s}), do: "The website answered with an error (HTTP #{s})."
  def describe(:not_a_manifest), do: "The link doesn't lead to a IIIF manifest."
  def describe(:too_large), do: "The manifest is too large for us to read."
  def describe(:timeout), do: "The website took too long to answer."
  def describe(:too_many_redirects), do: "The link redirects too many times."

  def describe({:multi_volume, _}),
    do: "The link leads to a work in several volumes; please request one volume's manifest."

  def describe({:not_public, host}),
    do: "#{String.slice(host, 0, 200)} isn't a website on the public internet."

  def describe({:off_domain, url}),
    do:
      "The link redirects away from the institution's website (to #{String.slice(url, 0, 200)})."

  def describe(_), do: "We couldn't read the manifest from the website."
end
