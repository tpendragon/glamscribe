defmodule GlamScribe.ManifestLookup do
  @moduledoc """
  Find our item for a source manifest URL, as a viewer plugin or browser
  extension would ask: "is there OCR for the manifest I'm showing?"

  The URL a viewer holds is often not byte-for-byte the one we ingested, so
  a lookup also tries the small set of spellings that name the same
  manifest (`candidates/1`): `http`/`https`, a trailing slash, a `.json`
  suffix on `/manifest`, and, for Figgy, each of its resource types (the
  same UUID is served under `scanned_resources` and `ephemera_folders`).
  Our own forked manifest (`/iiif/items/:id/manifest.json`) resolves to its
  item too. Gold (eval) items are never found, as for the other public
  endpoints (`GlamScribe.Dataset.item_freshness/1`).
  """
  import Ecto.Query

  alias GlamScribe.Repo
  alias GlamScribe.Library.{Item, ManifestRequest, Page}

  @figgy_host "figgy.princeton.edu"
  @figgy_types ~w(scanned_resources ephemera_folders)
  @max_length 2048

  @doc """
  Normalize the `manifest` parameter: `{:ok, url}` (trimmed, without a
  `#fragment`) or `{:error, :invalid}` (not an absolute http(s) URL, or
  absurdly long).

      iex> GlamScribe.ManifestLookup.parse(" https://example.org/m.json#x ")
      {:ok, "https://example.org/m.json"}

      iex> GlamScribe.ManifestLookup.parse("ftp://example.org/m")
      {:error, :invalid}
  """
  def parse(input) when is_binary(input) do
    url = input |> String.trim() |> String.split("#", parts: 2) |> hd()

    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h}}
      when s in ["http", "https"] and is_binary(h) and h != "" and byte_size(url) <= @max_length ->
        {:ok, url}

      _ ->
        {:error, :invalid}
    end
  end

  def parse(_), do: {:error, :invalid}

  @doc """
  The spellings of `url` that name the same manifest, `url` first.

      iex> GlamScribe.ManifestLookup.candidates("http://example.org/a/manifest.json")
      ...> |> Enum.sort()
      ["http://example.org/a/manifest", "http://example.org/a/manifest.json",
       "http://example.org/a/manifest.json/", "http://example.org/a/manifest/",
       "https://example.org/a/manifest", "https://example.org/a/manifest.json",
       "https://example.org/a/manifest.json/", "https://example.org/a/manifest/"]
  """
  def candidates(url) do
    uri = URI.parse(url)
    base_path = (uri.path || "") |> String.trim_trailing("/")

    stems =
      case figgy_uuid(uri) do
        nil -> [base_path]
        uuid -> [base_path | Enum.map(@figgy_types, &"/concern/#{&1}/#{uuid}/manifest")]
      end

    paths =
      for stem <- Enum.uniq(stems),
          stem <- json_variants(stem),
          path <- [stem, stem <> "/"],
          do: path

    variants =
      for scheme <- ["https", "http"],
          path <- paths,
          do: URI.to_string(%{uri | scheme: scheme, path: path, port: port(uri)})

    Enum.uniq([url | variants])
  end

  # keep an explicit port; drop the original scheme's default one, which
  # would otherwise be printed once the scheme changes (http://host:443/)
  defp port(%URI{scheme: s, port: p}) do
    if p == URI.default_port(s), do: nil, else: p
  end

  defp json_variants(path) do
    cond do
      String.ends_with?(path, "/manifest.json") ->
        [path, String.replace_suffix(path, ".json", "")]

      String.ends_with?(path, "/manifest") ->
        [path, path <> ".json"]

      true ->
        [path]
    end
  end

  defp figgy_uuid(%URI{host: @figgy_host, path: path}) when is_binary(path) do
    case Regex.run(~r"^/concern/[a-z_]+/([0-9a-f-]{36})/manifest", path) do
      [_, uuid] -> uuid
      _ -> nil
    end
  end

  defp figgy_uuid(_), do: nil

  @doc """
  The item for a manifest URL (already `parse/1`d), or nil. `own_base` is
  this server's URL (`GlamScribeWeb.Endpoint.url/0`), so our forked
  manifests resolve to their item.
  """
  def find_item(url, own_base) do
    case own_item_id(url, own_base) do
      nil ->
        Repo.one(
          from i in Item,
            where: i.manifest_url in ^candidates(url) and i.status != "gold",
            order_by: [asc: i.inserted_at],
            limit: 1
        )

      id ->
        Repo.one(from i in Item, where: i.id == ^id and i.status != "gold")
    end
  end

  defp own_item_id(url, own_base) do
    with %URI{host: host, path: path} when is_binary(path) <- URI.parse(url),
         %URI{host: ^host} <- URI.parse(own_base),
         [_, id] <- Regex.run(~r{^/iiif/items/([^/]+)/manifest\.json$}, path) do
      URI.decode(id)
    else
      _ -> nil
    end
  end

  @doc """
  The most recent manifest request for any spelling of `url` that hasn't
  become an item yet (so a client can show "requested, waiting"), or nil.
  """
  def latest_request(url) do
    Repo.one(
      from r in ManifestRequest,
        where: r.url in ^candidates(url) and is_nil(r.item_id),
        order_by: [desc: r.inserted_at, desc: r.id],
        limit: 1
    )
  end

  @doc """
  The finished page whose source canvas id is exactly `canvas_id`, with its
  item: `{item, page}`, or nil (unknown, not read yet, or a gold item's).
  One query on the partial index `pages (canvas_id) WHERE status = 'done'`;
  a canvas in two items gives the most recently read.
  """
  def find_done_page(canvas_id) when is_binary(canvas_id),
    do: Repo.one(done_page_query(canvas_id))

  @doc false
  # (its own function so a test can EXPLAIN it)
  def done_page_query(canvas_id) do
    from p in Page,
      join: i in Item,
      on: i.id == p.item_id,
      where: p.canvas_id == ^canvas_id and p.status == "done" and i.status != "gold",
      order_by: [desc: p.updated_at, desc: p.id],
      limit: 1,
      select: {i, p}
  end
end
