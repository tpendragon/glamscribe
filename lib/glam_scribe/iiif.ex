defmodule GlamScribe.IIIF do
  @moduledoc """
  IIIF Presentation (v2 + v3) manifest parsing and Image API helpers.

  Page images are never stored at full resolution: we ask the IIIF image
  server for a working-size rendition (for layout) and for full-resolution
  crops of individual regions (for recognition).
  """

  @figgy "https://figgy.princeton.edu/concern/scanned_resources"

  @doc "Accepts a manifest URL, a Figgy UUID, or a digital-collections item URL."
  def manifest_url(input) do
    input = String.trim(input)

    cond do
      String.starts_with?(input, "http") and String.contains?(input, "/manifest") ->
        input

      uuid = Regex.run(~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/, input) ->
        "#{@figgy}/#{hd(uuid)}/manifest"

      true ->
        raise ArgumentError, "can't make a manifest URL from #{inspect(input)}"
    end
  end

  @figgy_types ~w(scanned_resources ephemera_folders)

  @doc """
  Resolve any accepted input to a parsed manifest. Bare UUIDs / item URLs
  are tried against each Figgy resource type (most of the collection is
  EphemeraFolders, not ScannedResources).
  """
  def resolve(input) do
    url = manifest_url(input)

    if String.starts_with?(url, @figgy) do
      id = url |> String.split("/") |> Enum.at(-2)

      Enum.reduce_while(@figgy_types, {:error, :not_found}, fn type, acc ->
        case fetch_manifest("https://figgy.princeton.edu/concern/#{type}/#{id}/manifest") do
          {:ok, m} -> {:halt, {:ok, m}}
          {:error, {:http, 404}} -> {:cont, acc}
          err -> {:halt, err}
        end
      end)
    else
      fetch_manifest(url)
    end
  end

  @doc """
  Fetch and parse the manifest at `url`. The parsed map also carries
  `:source`, the fetched document (`fetch_document/2`), so the caller can
  store it (`GlamScribe.IIIF.ManifestStore.put/2`).

  A IIIF Collection (a multi-volume work, one manifest per volume, or a
  library's collection of items, perhaps of other collections):
  `{:error, {:multi_volume, %{label: title, volumes: [manifest_url],
  collections: [collection_url]}}}` (`GlamScribe.Library.ingest_all/2`
  ingests each volume; `GlamScribe.ManifestRequests` requests each member).
  JSON that is neither, or an empty collection: `{:error, :not_a_manifest}`.
  """
  def fetch_manifest(url, opts \\ []) do
    with {:ok, doc} <- fetch_document(url, opts) do
      case {volumes(doc.json), collections(doc.json)} do
        {nil, _} ->
          parsed(doc, url)

        {[], []} ->
          {:error, :not_a_manifest}

        {urls, nested} ->
          {:error,
           {:multi_volume, %{label: label(doc.json["label"]), volumes: urls, collections: nested}}}
      end
    end
  end

  defp parsed(doc, url) do
    case parse(doc.json, url) do
      nil -> {:error, :not_a_manifest}
      m -> {:ok, Map.put(m, :source, doc)}
    end
  end

  @doc """
  The manifests of a IIIF Collection (v2 `manifests`, or `members` of type
  `sc:Manifest`; v3 `items` of type Manifest), or nil for anything that
  isn't a collection.
  """
  def volumes(%{"manifests" => ms}) when is_list(ms),
    do: for(%{"@id" => u} <- ms, is_binary(u), do: u)

  def volumes(%{"members" => ms}) when is_list(ms), do: members(ms, "sc:Manifest")
  def volumes(%{"collections" => cs}) when is_list(cs), do: []

  def volumes(%{"type" => "Collection", "items" => items}) when is_list(items),
    do: for(%{"type" => "Manifest", "id" => u} <- items, is_binary(u), do: u)

  def volumes(_), do: nil

  @doc """
  The collections a IIIF Collection lists (v2 `collections`, or `members`
  of type `sc:Collection`; v3 `items` of type Collection): `[]` for none.

      iex> GlamScribe.IIIF.collections(%{"collections" => [%{"@id" => "https://x.org/c1"}], "members" => [%{"@type" => "sc:Collection", "@id" => "https://x.org/c2"}]})
      ["https://x.org/c1", "https://x.org/c2"]
      iex> GlamScribe.IIIF.collections(%{"type" => "Collection", "items" => [%{"type" => "Collection", "id" => "https://x.org/c"}, %{"type" => "Manifest", "id" => "https://x.org/m"}]})
      ["https://x.org/c"]
      iex> GlamScribe.IIIF.collections(%{"label" => "a manifest"})
      []
  """
  def collections(%{"type" => "Collection", "items" => items}) when is_list(items),
    do: for(%{"type" => "Collection", "id" => u} <- items, is_binary(u), do: u)

  def collections(json) when is_map(json) do
    v2 = for %{"@id" => u} <- List.wrap(json["collections"]), is_binary(u), do: u
    v2 ++ members(List.wrap(json["members"]), "sc:Collection")
  end

  defp members(ms, type), do: for(%{"@type" => ^type, "@id" => u} <- ms, is_binary(u), do: u)

  @max_bytes 20 * 1024 * 1024

  @doc """
  GET a IIIF JSON document, bounded:

    * the body may be at most `:max_bytes` (default 20 MB,
      `config :glam_scribe, :manifest_max_bytes`); a bigger one is abandoned
      as it arrives: `{:error, :too_large}`;
    * 5 s to connect, 15 s between packets, one retry on transient errors,
      and `:deadline_ms` (default 45 s) for the whole thing:
      `{:error, :timeout}`;
    * politely: it first waits for the host's next slot
      (`GlamScribe.HostThrottle`, one request a second per host across
      every node), and says who's asking (`GlamScribe.HTTP.user_agent/0`).

  With `:etag` / `:last_modified` (from an earlier response) it is a
  conditional GET, and an unchanged document gives `:not_modified`.

  With `redirect: false` redirects aren't followed: a 3xx with a `Location`
  is `{:error, {:redirect, location}}`, for callers that check where they
  are sent (`GlamScribe.ManifestRequests`).

  Returns `{:ok, %{url:, body: raw_binary, json: map, etag:, last_modified:}}`.
  """
  def fetch_document(url, opts \\ []) do
    max =
      Keyword.get(
        opts,
        :max_bytes,
        Application.get_env(:glam_scribe, :manifest_max_bytes, @max_bytes)
      )

    deadline = Keyword.get(opts, :deadline_ms, 45_000)

    headers =
      [
        {"user-agent", GlamScribe.HTTP.user_agent()},
        {"if-none-match", opts[:etag]},
        {"if-modified-since", opts[:last_modified]}
      ]
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)

    # before the deadline starts: a queue for the host isn't a slow server
    GlamScribe.HostThrottle.wait(url)

    task =
      Task.async(fn ->
        try do
          [
            headers: headers,
            into: capped_body(max),
            decode_body: false,
            connect_options: [timeout: 5_000],
            receive_timeout: 15_000,
            retry: :transient,
            max_retries: 1,
            redirect: Keyword.get(opts, :redirect, true)
          ]
          |> GlamScribe.HTTP.new()
          |> Req.get(url: url)
        rescue
          e -> {:error, e}
        end
      end)

    case Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, resp}} -> document(resp, url)
      {:ok, {:error, e}} -> {:error, e}
      nil -> {:error, :timeout}
    end
  end

  # collect a 200's body, giving up once it passes `max` bytes
  defp capped_body(max) do
    fn {:data, data}, {req, resp} ->
      if resp.status == 200 do
        size = (Req.Response.get_private(resp, :size) || 0) + byte_size(data)

        if size > max do
          {:halt, {req, Req.Response.put_private(resp, :too_large, true)}}
        else
          chunks = [Req.Response.get_private(resp, :chunks) || [] | data]

          {:cont,
           {req,
            resp
            |> Req.Response.put_private(:size, size)
            |> Req.Response.put_private(:chunks, chunks)}}
        end
      else
        {:cont, {req, resp}}
      end
    end
  end

  defp document(%{status: 200} = resp, url) do
    if Req.Response.get_private(resp, :too_large) do
      {:error, :too_large}
    else
      body = IO.iodata_to_binary(Req.Response.get_private(resp, :chunks) || [])

      case Jason.decode(body) do
        {:ok, json} when is_map(json) ->
          {:ok,
           %{
             url: url,
             body: body,
             json: json,
             etag: header(resp, "etag"),
             last_modified: header(resp, "last-modified")
           }}

        {:ok, _} ->
          {:error, :not_a_manifest}

        {:error, _} ->
          {:error, :not_a_manifest}
      end
    end
  end

  defp document(%{status: 304}, _url), do: :not_modified

  defp document(%{status: s} = resp, _url) when s in [301, 302, 303, 307, 308] do
    case header(resp, "location") do
      nil -> {:error, {:http, s}}
      location -> {:error, {:redirect, location}}
    end
  end

  defp document(%{status: s}, _url), do: {:error, {:http, s}}

  defp header(resp, name), do: resp |> Req.Response.get_header(name) |> List.first()

  @doc false
  def parse(%{"sequences" => [seq | _]} = m, url) do
    canvases =
      seq
      |> Map.get("canvases", [])
      |> Enum.with_index()
      |> Enum.map(fn {c, i} ->
        img = c |> Map.get("images", []) |> List.first() || %{}
        res = Map.get(img, "resource", %{})
        svc = res |> Map.get("service", %{}) |> List.wrap() |> List.first() || %{}

        %{
          index: i,
          canvas_id: c["@id"],
          label: label(c["label"]),
          width: c["width"],
          height: c["height"],
          image_service: svc["@id"]
        }
      end)

    %{
      id: item_id(m["@id"] || url),
      manifest_url: url,
      label: label(m["label"]),
      viewing_direction: m["viewingDirection"],
      metadata: metadata(m["metadata"]),
      canvases: canvases
    }
  end

  def parse(%{"items" => items} = m, url) do
    canvases =
      items
      |> Enum.with_index()
      |> Enum.map(fn {c, i} ->
        body =
          get_in(c, ["items", Access.at(0), "items", Access.at(0), "body"]) || %{}

        svc = body |> Map.get("service", []) |> List.wrap() |> List.first() || %{}

        %{
          index: i,
          canvas_id: c["id"],
          label: label(c["label"]),
          width: c["width"],
          height: c["height"],
          image_service: svc["id"] || svc["@id"]
        }
      end)

    %{
      id: item_id(m["id"] || url),
      manifest_url: url,
      label: label(m["label"]),
      viewing_direction: m["viewingDirection"],
      metadata: metadata(m["metadata"]),
      canvases: canvases
    }
  end

  def parse(_json, _url), do: nil

  @doc "The item id a manifest URL gives: its UUID, or a hash of the URL."
  def item_id(url) do
    case Regex.run(~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/, url || "") do
      [id] -> id
      _ -> :crypto.hash(:sha, url) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    end
  end

  defp label(nil), do: nil
  defp label(s) when is_binary(s), do: String.trim(s)
  defp label([h | _]), do: label(h)
  defp label(%{"@value" => v}), do: label(v)
  defp label(%{} = lang_map), do: lang_map |> Map.values() |> List.first() |> label()
  defp label(other), do: to_string(other)

  defp metadata(nil), do: %{}

  defp metadata(list) when is_list(list) do
    for %{"label" => l, "value" => v} <- list, into: %{} do
      {label(l), v |> List.wrap() |> Enum.map(&label/1) |> Enum.join("; ")}
    end
  end

  # ---- Image API -----------------------------------------------------------

  @doc """
  The longest side to ask an image server for: `max`, but never more than
  the image's own longest side when its size (`w` × `h`) is known. Some
  servers (TAMU's) refuse to upscale (403), so a small page asked for at
  1600 px comes back as nothing.

      iex> GlamScribe.IIIF.fit(1600, 261, 868)
      868
      iex> GlamScribe.IIIF.fit(1600, 3000, 4000)
      1600
      iex> GlamScribe.IIIF.fit(1600, nil, nil)
      1600
  """
  def fit(max, w, h) when is_integer(w) and is_integer(h) and w > 0 and h > 0,
    do: min(max, max(w, h))

  def fit(max, _w, _h), do: max

  @doc "URL for the whole image scaled to fit within `max` px."
  def image_url(service, max \\ 2000, rotation \\ 0),
    do: "#{service}/full/!#{max},#{max}/#{rotation}/default.jpg"

  @doc """
  URL for a region given in full-resolution pixel coords [x1,y1,x2,y2],
  scaled so the longest side is at most `max` px (never upscaled).
  """
  def region_url(service, bbox, max \\ 1600, rotation \\ 0)

  def region_url(service, [x1, y1, x2, y2], max, rotation) do
    x = round(x1)
    y = round(y1)
    w = max(round(x2 - x1), 1)
    h = max(round(y2 - y1), 1)
    size = if max(w, h) > max, do: "!#{max},#{max}", else: "full"
    # IIIF crops first, then rotates (clockwise degrees)
    "#{service}/#{x},#{y},#{w},#{h}/#{size}/#{rotation}/default.jpg"
  end

  @doc """
  Download (with a disk cache, unless `config :glam_scribe, :image_cache` is
  nil) and return binary jpg data.
  """
  def fetch_image(url) do
    path = cache_dir() && cache_path(url)

    if path && File.exists?(path) do
      {:ok, File.read!(path)}
    else
      req = GlamScribe.HTTP.new(receive_timeout: 120_000, retry: :transient, decode_body: false)

      case Req.get(req, url: url) do
        {:ok, %{status: 200, body: body}} ->
          if path do
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, body)
          end

          {:ok, body}

        {:ok, %{status: s}} ->
          {:error, {:http, s, url}}

        {:error, e} ->
          {:error, e}
      end
    end
  end

  def cache_path(url) do
    h = :crypto.hash(:sha256, url) |> Base.encode16(case: :lower)
    Path.join([cache_dir(), binary_part(h, 0, 2), h <> ".jpg"])
  end

  def cache_dir, do: Application.get_env(:glam_scribe, :image_cache, "priv/cache/images")
end
