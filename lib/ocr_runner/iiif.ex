defmodule OcrRunner.IIIF do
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

  def fetch_manifest(url) do
    with {:ok, json} <- fetch_json(url), do: {:ok, parse(json, url)}
  end

  @doc "GET a IIIF JSON document (manifest), decoded but not parsed."
  def fetch_json(url) do
    case Req.get(url, receive_timeout: 60_000, retry: :transient) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: 200, body: body}} -> Jason.decode(body)
      {:ok, %{status: s}} -> {:error, {:http, s}}
      {:error, e} -> {:error, e}
    end
  end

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

  defp item_id(url) do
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

  @doc "URL for the whole image scaled to fit within `max` px."
  def image_url(service, max \\ 2000), do: "#{service}/full/!#{max},#{max}/0/default.jpg"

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

  @doc "Download (with a disk cache) and return binary jpg data."
  def fetch_image(url) do
    path = cache_path(url)

    if File.exists?(path) do
      {:ok, File.read!(path)}
    else
      case Req.get(url, receive_timeout: 120_000, retry: :transient, decode_body: false) do
        {:ok, %{status: 200, body: body}} ->
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, body)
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

  def cache_dir, do: Application.get_env(:ocr_runner, :image_cache, "priv/cache/images")
end
