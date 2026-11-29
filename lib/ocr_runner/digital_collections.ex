defmodule OcrRunner.DigitalCollections do
  @moduledoc """
  Enumerates collections on Princeton's Digital Collections site
  (https://digital-collections.princeton.edu).

  The site has no JSON API (its search answers `Accept: application/json`
  with 406), so we read its HTML the same way `router/sample.py` does:

    * a collection page, `/collections/<slug>`, gives the title, the item
      count ("3,031 Items") and the collection's search facet value (its
      "browse all" link is `/search?filter[collection][]=<title>`);
    * the search page, `/search?filter[collection][]=<value>&per_page=N&page=P`,
      lists the items as links to `/i/<title-slug>/item/<figgy uuid>` and
      reports "N Results". The Figgy UUID is all `OcrRunner.Library.ingest/2`
      needs. A page past the end lists no items.

  Results are sorted newest-first (`sort_by=recently_added`), so an item
  added while we page through pushes the rest down a slot: at worst we see
  an item twice, never skip one.

  Only this site is ever fetched (inputs naming another host are refused).
  Configure with `config :ocr_runner, OcrRunner.DigitalCollections`:
  `:base_url`, `:per_page` (default 100), `:req_options` (extra Req options).
  """

  @default_base "https://digital-collections.princeton.edu"
  @user_agent "ocr-runner (collaborative OCR coordinator)"
  @uuid ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/

  @type collection :: %{
          slug: String.t(),
          title: String.t(),
          filter: String.t(),
          source_url: String.t(),
          item_count: non_neg_integer()
        }

  def base_url, do: config(:base_url, @default_base)
  def per_page, do: config(:per_page, 100)

  defp config(key, default),
    do: Application.get_env(:ocr_runner, __MODULE__, []) |> Keyword.get(key, default)

  # ---- input parsing ------------------------------------------------------------

  @doc """
  Parse user input without any network access. Accepts

    * a collection URL: `https://digital-collections.princeton.edu/collections/<slug>`
      (with or without scheme, trailing slash, query string or fragment);
    * a path, `/collections/<slug>`, or a bare slug;
    * a search URL filtered to one collection:
      `.../search?filter[collection][]=<name>`.

  Returns `{:slug, slug}`, `{:filter, name}` or `{:error, reason}`.
  """
  def parse_input(input) when is_binary(input) do
    input = String.trim(input)
    host = URI.parse(base_url()).host

    uri =
      cond do
        String.match?(input, ~r{^https?://}i) -> URI.parse(input)
        String.starts_with?(input, host <> "/") -> URI.parse("https://" <> input)
        true -> %URI{path: input}
      end

    cond do
      input == "" ->
        {:error, :blank}

      uri.host != nil and String.downcase(uri.host) != host ->
        {:error, :unsupported_host}

      true ->
        parse_path(uri)
    end
  end

  def parse_input(_), do: {:error, :blank}

  defp parse_path(%URI{path: path, query: query}) do
    segments = String.split(path || "", "/", trim: true)

    case segments do
      ["collections", slug | _] ->
        check_slug(slug)

      ["search"] ->
        case collection_filter(query) do
          nil -> {:error, :invalid_input}
          name -> {:filter, name}
        end

      [slug] ->
        check_slug(slug)

      _ ->
        {:error, :invalid_input}
    end
  end

  defp check_slug(slug) do
    slug = URI.decode(slug)
    if slug =~ ~r/^[A-Za-z0-9][A-Za-z0-9_.-]*$/, do: {:slug, slug}, else: {:error, :invalid_input}
  end

  defp collection_filter(nil), do: nil

  defp collection_filter(query) do
    query
    |> URI.query_decoder()
    |> Enum.find_value(fn
      {"filter[collection][]", v} when v != "" -> v
      {"filter[collection]", v} when v != "" -> v
      _ -> nil
    end)
  end

  # ---- resolution -----------------------------------------------------------

  @doc """
  Resolve input to a collection: `{:ok, %{slug, title, filter, source_url,
  item_count}}`, or `{:error, reason}` with reason one of `:blank`,
  `:invalid_input`, `:unsupported_host`, `:not_found` (no such collection),
  `{:http, status}` or a transport error.
  """
  @spec resolve(String.t()) :: {:ok, collection()} | {:error, term()}
  def resolve(input) do
    case parse_input(input) do
      {:slug, slug} -> resolve_slug(slug)
      {:filter, name} -> resolve_filter(name)
      {:error, _} = err -> err
    end
  end

  defp resolve_slug(slug) do
    url = "#{base_url()}/collections/#{URI.encode(slug)}"

    with {:ok, html} <- get(url) do
      title = og_title(html) || h1(html)
      filter = filter_link(html) || title

      if filter in [nil, ""] do
        {:error, :not_found}
      else
        count =
          case items_pill(html) do
            nil -> search_count(filter)
            n -> {:ok, n}
          end

        with {:ok, n} <- count do
          {:ok,
           %{slug: slug, title: title || filter, filter: filter, source_url: url, item_count: n}}
        end
      end
    end
  end

  defp resolve_filter(name) do
    case search_count(name) do
      {:ok, 0} ->
        {:error, :not_found}

      {:ok, n} ->
        {:ok,
         %{
           slug: slugify(name),
           title: name,
           filter: name,
           source_url: search_url(name),
           item_count: n
         }}

      err ->
        err
    end
  end

  defp search_count(filter) do
    with {:ok, %{total: total}} <- fetch_page(%{filter: filter}, 1, 1), do: {:ok, total}
  end

  @doc "Title, slug and item count of a collection (one or two requests)."
  def preview(input) do
    with {:ok, c} <- resolve(input) do
      {:ok, Map.take(c, [:title, :slug, :item_count, :source_url])}
    end
  end

  # ---- paging ---------------------------------------------------------------

  @doc """
  One page of a collection's search results:
  `{:ok, %{ids: [uuid], total: n}}`. `collection` is anything with a
  `:filter` (a resolved map or an `OcrRunner.Library.Collection`).
  """
  def fetch_page(%{filter: filter}, page, per_page \\ per_page()) do
    with {:ok, html} <- get(search_url(filter, page, per_page)) do
      {:ok, %{ids: item_ids(html), total: results_count(html)}}
    end
  end

  @doc """
  Lazily page through a collection, yielding Figgy item UUIDs (each a valid
  input to `OcrRunner.IIIF.manifest_url/1` / `OcrRunner.Library.ingest/2`).
  Raises on HTTP errors; `OcrRunner.Workers.IngestCollection` uses
  `fetch_page/3` instead so it can resume. Options: `:start_page`,
  `:per_page`.
  """
  def stream_items(collection, opts \\ []) do
    per_page = Keyword.get(opts, :per_page, per_page())

    Stream.resource(
      fn -> {Keyword.get(opts, :start_page, 1), MapSet.new()} end,
      fn
        :halt ->
          {:halt, :halt}

        {page, seen} ->
          case fetch_page(collection, page, per_page) do
            {:ok, %{ids: []}} ->
              {:halt, :halt}

            {:ok, %{ids: ids}} ->
              new = Enum.reject(ids, &MapSet.member?(seen, &1))
              next = if length(ids) < per_page, do: :halt, else: {page + 1, Enum.into(new, seen)}
              {new, next}

            {:error, e} ->
              raise "digital collections search failed on page #{page}: #{inspect(e)}"
          end
      end,
      fn _ -> :ok end
    )
  end

  @doc "The search URL for a collection facet value."
  def search_url(filter, page \\ nil, per_page \\ nil) do
    params =
      [{"q", ""}, {"filter[collection][]", filter}] ++
        if(page,
          do: [{"sort_by", "recently_added"}, {"per_page", per_page}, {"page", page}],
          else: []
        )

    "#{base_url()}/search?" <> URI.encode_query(params)
  end

  # ---- HTML scraping --------------------------------------------------------------

  @doc false
  def item_ids(html) do
    ~r|href="(?:/i/[^"/]*)?/item/([0-9a-f-]{36})"|
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.filter(&Regex.match?(@uuid, &1))
    |> Enum.uniq()
  end

  @doc false
  def results_count(html) do
    case Regex.run(~r/([0-9][0-9,]*)\s+Results/, html) do
      [_, n] -> parse_int(n)
      _ -> 0
    end
  end

  defp items_pill(html) do
    case Regex.run(~r/>\s*([0-9][0-9,]*)\s+Items\s*</, html) do
      [_, n] -> parse_int(n)
      _ -> nil
    end
  end

  defp og_title(html) do
    case Regex.run(~r/<meta[^>]+property="og:title"[^>]+content="([^"]*)"/, html) do
      [_, t] -> blank_nil(unescape(t))
      _ -> nil
    end
  end

  defp h1(html) do
    case Regex.run(~r{<h1[^>]*>(.*?)</h1>}s, html) do
      [_, t] -> t |> String.replace(~r/<[^>]+>/, "") |> unescape() |> blank_nil()
      _ -> nil
    end
  end

  # the collection's own "browse all" link: a search filtered by collection only
  defp filter_link(html) do
    ~r{href="/search\?([^"]*)"}
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&unescape/1)
    |> Enum.find_value(fn query ->
      pairs = URI.query_decoder(query) |> Enum.to_list()

      case pairs do
        [{"filter[collection][]", v}] -> blank_nil(v)
        _ -> nil
      end
    end)
  end

  defp parse_int(s), do: s |> String.replace(",", "") |> String.to_integer()

  defp blank_nil(s) do
    case String.trim(s) do
      "" -> nil
      t -> t
    end
  end

  defp unescape(s) do
    s
    |> String.replace(~r/&#(\d+);/, fn m ->
      [_, n] = Regex.run(~r/&#(\d+);/, m)
      <<String.to_integer(n)::utf8>>
    end)
    |> String.replace(~r/&#x([0-9a-fA-F]+);/, fn m ->
      [_, n] = Regex.run(~r/&#x([0-9a-fA-F]+);/, m)
      <<String.to_integer(n, 16)::utf8>>
    end)
    |> String.replace("&quot;", "\"")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  @doc false
  def slugify(name) do
    name
    |> String.normalize(:nfd)
    |> String.replace(~r/[^A-Za-z0-9]+/, "-")
    |> String.trim("-")
    |> String.downcase()
    |> case do
      "" -> "collection"
      s -> s
    end
  end

  # ---- HTTP -------------------------------------------------------------------

  defp get(url) do
    opts =
      [
        headers: [{"user-agent", @user_agent}],
        receive_timeout: 60_000,
        retry: :transient,
        decode_body: false
      ]
      |> Keyword.merge(config(:req_options, []))

    case Req.get(url, opts) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: s}} -> {:error, {:http, s}}
      {:error, e} -> {:error, e}
    end
  end
end
