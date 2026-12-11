defmodule GlamScribe.Institutions do
  @moduledoc """
  The institutions whose manifests the library accepts.

  Every item belongs to the institution of its manifest URL's host, keyed by
  registrable domain (`domain_for_host/1`): `figgy.princeton.edu` and
  `iiif.harvardx.harvard.edu` are `princeton.edu` and `harvard.edu`.

  Where an institution comes from:

    * an admin ingest (`GlamScribe.Library.ingest/2`, collections, mix tasks)
      approves its domain implicitly (`ensure_approved/2`): admins are
      trusted, and ingesting from a domain is approving it;
    * a public request (`GlamScribe.ManifestRequests`) for any public
      website creates it as `"pending"` (`ensure_requested/1`). Nothing is
      fetched from a pending or rejected domain; `approve/2` enqueues its
      waiting requests, `reject/2` rejects them.

  Public requests must name a public website (`validate_request_url/1`,
  `GlamScribe.PublicAddress.public_name?/1`: no IP literal, `localhost`, or
  internal name); at each fetch the host must also resolve only to public
  addresses, and redirects are only followed within the same approved domain
  (`GlamScribe.ManifestRequests`).
  """

  import Ecto.Query
  alias GlamScribe.{ManifestRequests, PublicAddress, Repo}
  alias GlamScribe.Library.{Institution, Item, ManifestRequest, Page}

  # ---- domains and URLs --------------------------------------------------------

  @doc """
  The registrable domain of a host: the last two labels of a `.edu` host,
  otherwise the host without a leading `www.` (admins may ingest from
  anywhere; those domains are only ever approved by an admin ingest).

      iex> GlamScribe.Institutions.domain_for_host("figgy.princeton.edu")
      "princeton.edu"
      iex> GlamScribe.Institutions.domain_for_host("IIIF.HarvardX.Harvard.EDU")
      "harvard.edu"
      iex> GlamScribe.Institutions.domain_for_host("www.e-codices.ch")
      "e-codices.ch"
      iex> GlamScribe.Institutions.domain_for_host("")
      nil
  """
  def domain_for_host(host) when is_binary(host) and host != "" do
    host = String.downcase(host)

    if String.ends_with?(host, ".edu") do
      host |> String.split(".") |> Enum.take(-2) |> Enum.join(".")
    else
      String.replace_prefix(host, "www.", "")
    end
  end

  def domain_for_host(_), do: nil

  @doc "The domain (`domain_for_host/1`) of a URL's host, or nil."
  def domain_for_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{host: host}} -> domain_for_host(host)
      {:error, _} -> nil
    end
  end

  def domain_for_url(_), do: nil

  @doc """
  Check a URL someone asks us to queue: `{:ok, %{url:, host:, domain:}}`
  (the URL normalised: host lowercased, fragment dropped) or
  `{:error, reason}` with reason one of `:blank`, `:invalid`, `:not_https`,
  `:credentials`, `:port`, `:not_public` (`error_message/1`).

      iex> GlamScribe.Institutions.validate_request_url("https://Figgy.Princeton.edu/concern/x/manifest#top")
      {:ok, %{url: "https://figgy.princeton.edu/concern/x/manifest", host: "figgy.princeton.edu", domain: "princeton.edu"}}
      iex> GlamScribe.Institutions.validate_request_url("https://www.e-codices.unifr.ch/metadata/iiif/csg-0001/manifest.json")
      {:ok, %{url: "https://www.e-codices.unifr.ch/metadata/iiif/csg-0001/manifest.json", host: "www.e-codices.unifr.ch", domain: "e-codices.unifr.ch"}}
      iex> GlamScribe.Institutions.validate_request_url("https://localhost/manifest")
      {:error, :not_public}
  """
  def validate_request_url(url) when is_binary(url) do
    url = String.trim(url)

    with :ok <- if(url == "", do: {:error, :blank}, else: :ok),
         :ok <- if(byte_size(url) > 2000, do: {:error, :invalid}, else: :ok),
         {:ok, %URI{} = uri} <- parse(url),
         :ok <- if(uri.scheme == "https", do: :ok, else: {:error, :not_https}),
         :ok <- if(is_nil(uri.userinfo), do: :ok, else: {:error, :credentials}),
         :ok <- if(uri.port in [nil, 443], do: :ok, else: {:error, :port}),
         host = String.downcase(uri.host),
         :ok <- if(PublicAddress.public_name?(host), do: :ok, else: {:error, :not_public}) do
      normalised = %URI{uri | host: host, fragment: nil, port: nil} |> URI.to_string()
      {:ok, %{url: normalised, host: host, domain: domain_for_host(host)}}
    end
  end

  def validate_request_url(_), do: {:error, :blank}

  defp parse(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h} = uri} when is_binary(s) and is_binary(h) and h != "" ->
        {:ok, %URI{uri | scheme: String.downcase(s)}}

      _ ->
        {:error, :invalid}
    end
  end

  @doc "Plain-language message for a `validate_request_url/1` error."
  def error_message(:blank), do: "Enter the link to the item."
  def error_message(:invalid), do: "This doesn't look like a web address."
  def error_message(:not_https), do: "The link must start with https://."
  def error_message(:credentials), do: "The link can't contain a user name or password."
  def error_message(:port), do: "The link can't include a port number (like :8080)."

  def error_message(:not_public),
    do: "The link must be to a public website (not an IP address or an internal name)."

  # ---- lookups -------------------------------------------------------------------

  def get!(id), do: Repo.get!(Institution, id)
  def get_by_domain(domain), do: Repo.get_by(Institution, domain: domain)

  @doc """
  A name to start with: the domain's first label, capitalised ("yale.edu" →
  "Yale"). Admins can rename it (`rename/2`).

      iex> GlamScribe.Institutions.default_name("yale.edu")
      "Yale"
  """
  def default_name(domain), do: domain |> String.split(".") |> hd() |> String.capitalize()

  @doc """
  The institution for a requested domain, created `"pending"` if it's new.
  """
  def ensure_requested(domain) do
    get_by_domain(domain) || insert!(domain, "pending", nil)
  end

  @doc """
  The institution for a domain an admin ingests from: created approved if
  new, approved if pending or rejected (`approve/2`, which also enqueues
  its waiting requests). Nil for a nil domain.
  """
  def ensure_approved(nil, _by), do: nil

  def ensure_approved(domain, by) do
    case get_by_domain(domain) do
      nil -> insert!(domain, "approved", by)
      %Institution{status: "approved"} = i -> i
      i -> elem(approve(i, by), 1)
    end
  end

  defp insert!(domain, status, by) do
    approved? = status == "approved"

    %Institution{
      domain: domain,
      status: status,
      approved_by: if(approved?, do: by),
      approved_at: if(approved?, do: now())
    }
    |> Institution.changeset(%{name: default_name(domain)})
    |> Repo.insert!(on_conflict: :nothing, conflict_target: :domain)

    # a concurrent insert of the same domain wins: read back whichever row exists
    get_by_domain(domain)
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  # ---- admin decisions -----------------------------------------------------------

  @doc """
  Approve an institution: its pending requests are enqueued for ingest.
  Returns `{:ok, institution}`.
  """
  def approve(%Institution{} = i, by) when is_binary(by) do
    {:ok, i} =
      i
      |> Ecto.Changeset.change(status: "approved", approved_by: by, approved_at: now())
      |> Repo.update()

    ManifestRequests.enqueue_pending(i)
    {:ok, i}
  end

  @doc "Reject an institution: its pending requests are rejected too."
  def reject(%Institution{} = i, by) when is_binary(by) do
    {:ok, i} =
      i
      |> Ecto.Changeset.change(status: "rejected", approved_by: nil, approved_at: nil)
      |> Repo.update()

    from(r in ManifestRequest, where: r.institution_id == ^i.id and r.status == "pending")
    |> Repo.update_all(
      set: [status: "rejected", decided_by: by, updated_at: NaiveDateTime.utc_now(:second)]
    )

    {:ok, i}
  end

  @doc "Change an institution's display name."
  def rename(%Institution{} = i, name) do
    i |> Institution.changeset(%{name: name}) |> Repo.update()
  end

  # ---- listings --------------------------------------------------------------------

  @doc """
  Every institution with its number of `items` and of `pending` requests,
  pending institutions first, then by name.
  """
  def list_all do
    items =
      from i in Item,
        where: i.status != "gold" and not is_nil(i.institution_id),
        group_by: i.institution_id,
        select: %{id: i.institution_id, n: count(i.id)}

    pending =
      from r in ManifestRequest,
        where: r.status == "pending",
        group_by: r.institution_id,
        select: %{id: r.institution_id, n: count(r.id)}

    Repo.all(
      from inst in Institution,
        left_join: it in subquery(items),
        on: it.id == inst.id,
        left_join: p in subquery(pending),
        on: p.id == inst.id,
        order_by: [
          asc:
            fragment(
              "CASE ? WHEN 'pending' THEN 0 WHEN 'approved' THEN 1 ELSE 2 END",
              inst.status
            ),
          asc: inst.name,
          asc: inst.id
        ],
        select: %{institution: inst, items: coalesce(it.n, 0), pending: coalesce(p.n, 0)}
    )
  end

  @doc """
  Pending institutions with their pending request count and up to
  `samples` of their requested URLs (newest first).
  """
  def list_pending(samples \\ 3) do
    for %{institution: %{status: "pending"} = inst, pending: n} <- list_all() do
      urls =
        Repo.all(
          from r in ManifestRequest,
            where: r.institution_id == ^inst.id and r.status == "pending",
            order_by: [desc: r.id],
            limit: ^samples,
            select: r.url
        )

      %{institution: inst, pending: n, sample_urls: urls}
    end
  end

  @doc "Approved institutions that have items, with their item counts, by name (library filter)."
  def with_items do
    list_all()
    |> Enum.filter(&(&1.institution.status == "approved" and &1.items > 0))
    |> Enum.map(&%{domain: &1.institution.domain, name: &1.institution.name, items: &1.items})
  end

  # ---- an institution's data (its public page, /institutions/:domain) -------------

  @doc "An approved institution by domain, or nil (pending and rejected ones aren't public)."
  def get_public(domain) when is_binary(domain),
    do: Repo.get_by(Institution, domain: String.downcase(domain), status: "approved")

  def get_public(_), do: nil

  @doc """
  The ids of an institution's items, in id order, for its bulk download
  (`GlamScribe.CollectionExports`): hidden gold-page holders left out.
  """
  def item_ids(institution_id) do
    Repo.all(
      from i in Item,
        where: i.institution_id == ^institution_id and i.status != "gold",
        order_by: i.id,
        select: i.id
    )
  end

  @doc """
  An institution's totals: `%{items:, items_with_text:, pages:, pages_done:}`
  (pages read, out of all its items' pages).
  """
  def totals(institution_id) do
    Repo.one(
      from i in Item,
        where: i.institution_id == ^institution_id and i.status != "gold",
        select: %{
          items: count(i.id),
          items_with_text: filter(count(i.id), i.pages_done > 0),
          pages: coalesce(sum(i.page_count), 0),
          pages_done: coalesce(sum(i.pages_done), 0)
        }
    )
  end

  @per_page 50

  @doc """
  One page (`page`, from 1) of an institution's items, most read first
  then by title, #{@per_page} a page, each `%{id, label, manifest_url,
  page_count, pages_done}`; `query` filters by title or manifest URL.
  """
  def items(institution_id, page \\ 1, query \\ "") do
    page = max(page, 1)

    from(i in Item,
      where: i.institution_id == ^institution_id and i.status != "gold",
      order_by: [desc: i.pages_done > 0, asc: i.sort_title, asc: i.id],
      limit: ^@per_page,
      offset: ^((page - 1) * @per_page),
      select: map(i, [:id, :label, :manifest_url, :page_count, :pages_done])
    )
    |> then(fn q ->
      case String.trim(to_string(query)) do
        "" ->
          q

        text ->
          like = "%" <> String.replace(text, ~r/[\\%_]/, "\\\\\\0") <> "%"
          where(q, [i], ilike(i.label, ^like) or ilike(i.manifest_url, ^like))
      end
    end)
    |> Repo.all()
  end

  def per_page, do: @per_page

  @doc """
  A canvas of the institution's to show how to reference our OCR from its
  own manifest: the first canvas with text of item `item_id` (one of the
  institution's), or of its first item with text. `%{item_id, label,
  manifest_url, canvas_id}` or nil.
  """
  def example_canvas(institution_id, item_id \\ nil) do
    from(p in Page,
      join: i in Item,
      on: i.id == p.item_id,
      where:
        i.institution_id == ^institution_id and i.status != "gold" and p.status == "done" and
          not is_nil(p.canvas_id),
      order_by: [asc: i.id, asc: p.canvas_index],
      limit: 1,
      select: %{
        item_id: i.id,
        label: i.label,
        manifest_url: i.manifest_url,
        canvas_id: p.canvas_id
      }
    )
    |> then(fn q -> if item_id, do: where(q, [_p, i], i.id == ^item_id), else: q end)
    |> Repo.one()
  end

  @doc """
  Approved institutions with items, with their totals
  (`%{institution, items, pages_done}`), by name: the /institutions index.
  """
  def list_public do
    Repo.all(
      from inst in Institution,
        join: i in Item,
        on: i.institution_id == inst.id and i.status != "gold",
        where: inst.status == "approved",
        group_by: inst.id,
        order_by: [asc: inst.name, asc: inst.id],
        select: %{
          institution: inst,
          items: count(i.id),
          pages_done: coalesce(sum(i.pages_done), 0)
        }
    )
  end

  @doc """
  Every item with pages waiting for volunteers (`offered` or `leased`):
  `%{item_id, label, institution_id, open, done}`, `done` its finished
  pages. Counted per item from the (item_id, status) index, once, for
  everything the contribute page shows about open work (joining every open
  page to its item read the whole pages table).
  """
  def open_pages_per_item do
    open =
      from p in Page,
        where: p.status in ["offered", "leased"],
        group_by: p.item_id,
        select: %{item_id: p.item_id, n: count()}

    Repo.all(
      from o in subquery(open),
        join: i in Item,
        on: i.id == o.item_id,
        select: %{
          item_id: i.id,
          label: i.label,
          institution_id: i.institution_id,
          open: o.n,
          done: i.pages_done
        }
    )
  end

  @doc """
  Approved institutions with pages waiting for volunteers
  (`%{domain, name, waiting}`), most waiting first, from
  `open_pages_per_item/0` (or rows like its).
  """
  def with_waiting_pages(per_item \\ open_pages_per_item()) do
    waiting =
      per_item
      |> Enum.reject(&is_nil(&1.institution_id))
      |> Enum.group_by(& &1.institution_id, & &1.open)

    ids = Map.keys(waiting)

    from(i in Institution, where: i.id in ^ids and i.status == "approved")
    |> Repo.all()
    |> Enum.map(&%{domain: &1.domain, name: &1.name, waiting: Enum.sum(waiting[&1.id])})
    |> Enum.sort_by(&{-&1.waiting, &1.name})
  end

  @max_preferences 32

  @doc """
  Ids of the approved institutions among `domains` (a volunteer's
  preference): `nil` for no preference (nil or empty: anything, in queue
  order); unknown and unapproved domains are dropped, so a preference that
  names none of ours is `[]` (only those, i.e. nothing).
  """
  def preference_ids(nil), do: nil
  def preference_ids([]), do: nil

  def preference_ids(domains) when is_list(domains) do
    domains =
      domains
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase(String.trim(&1)))
      |> Enum.uniq()
      |> Enum.take(@max_preferences)

    Repo.all(
      from i in Institution,
        where: i.domain in ^domains and i.status == "approved",
        select: i.id
    )
  end

  @doc """
  Ids of the institutions whose items a worker is avoiding, given the
  image hosts it can't reach right now (`"repository.library.brown.edu"`):
  each host's domain (`domain_for_host/1`), any status. `[]` for none.
  """
  def host_ids(hosts) when is_list(hosts) do
    domains = hosts |> Enum.map(&domain_for_host/1) |> Enum.reject(&is_nil/1)
    Repo.all(from i in Institution, where: i.domain in ^domains, select: i.id)
  end
end
