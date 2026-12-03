defmodule GlamScribe.IIIFImage do
  @moduledoc """
  Images from any IIIF image server, for the command-line worker (the
  browser's is `browser_worker/iiif_image.js`, the same plan).

  Most servers make any size, region and rotation, so the usual URL
  (`GlamScribe.IIIF.image_url/3`, `region_url/4`) is asked first: one
  request. A level 0 server (Columbia's, for one) serves only the sizes and
  tiles its `info.json` lists and refuses anything else (404); then the plan
  comes from `info.json` (`plan/3`): a listed size big enough, else its tiles
  at the nearest scale stitched together, else the largest listed size. The
  crop, scaling and rotation the server wouldn't do are done here.
  """

  alias GlamScribe.IIIF

  # within this of the size asked for is close enough (OCR reads worse from a
  # smaller image)
  @near 0.95
  # more tiles than this and a coarser scale is used
  @max_tiles 120
  # the statuses that mean "not that size/region/rotation", not "no image"
  @refused [400, 403, 404, 501]

  @doc """
  The whole image as JPEG, its longest side at most `max` px (never larger
  than the image), turned `rotation` degrees clockwise (0, 90, 180, 270).
  """
  def fetch(service, max, rotation \\ 0) do
    case IIIF.fetch_image(IIIF.image_url(service, max, rotation)) do
      {:error, {:http, s, _}} when s in @refused ->
        with {:ok, info} <- info(service),
             {:ok, img, _, _} <- level0(service, info, max) do
          {:ok, img |> fit(max) |> rotate(rotation) |> jpeg()}
        end

      other ->
        other
    end
  end

  @doc """
  A region given in the image's full-size pixels `[x1, y1, x2, y2]`, as JPEG,
  its longest side at most `max` px (never upscaled), turned `rotation`
  degrees clockwise: `GlamScribe.IIIF.region_url/4`'s image from any server.
  """
  def fetch_region(service, [x1, y1, x2, y2] = bbox, max, rotation \\ 0) do
    case IIIF.fetch_image(IIIF.region_url(service, bbox, max, rotation)) do
      {:error, {:http, s, _}} when s in @refused ->
        with {:ok, info} <- info(service),
             {w, h} when is_integer(w) and w > 0 <- {info["width"], info["height"]},
             rw = max(x2 - x1, 1),
             rh = max(y2 - y1, 1),
             # the whole image at the scale that gives the region `max` px
             side = ceil(max(w, h) * min(1, max / max(rw, rh))),
             {:ok, img, {ox, oy}, k} <- level0(service, info, side, {x1, y1, rw, rh}) do
          {ih, iw, _} = img.shape
          x = clamp(round(x1 * k) - ox, 0, iw - 1)
          y = clamp(round(y1 * k) - oy, 0, ih - 1)
          cw = clamp(round(rw * k), 1, iw - x)
          ch = clamp(round(rh * k), 1, ih - y)

          {:ok, img |> crop(x, y, cw, ch) |> fit(max) |> rotate(rotation) |> jpeg()}
        else
          {:error, _} = err -> err
          # an info.json without a width
          {_, _} -> {:error, :no_image_size}
        end

      other ->
        other
    end
  end

  @doc """
  How to get an image at about `max` px from what `info.json` offers:
  `{:size, url}`, `{:tiles, {width, height}, [%{url, x, y, w, h}]}` (where
  each tile goes in the stitched image, which is `width` × `height`), or
  `:none`. Image API 3 asks for sizes as `w,h`, 2 as `w,`.

      iex> info = %{"width" => 4011, "height" => 5915,
      ...>   "sizes" => [%{"width" => 521, "height" => 768}, %{"width" => 868, "height" => 1280}],
      ...>   "tiles" => [%{"width" => 512, "scaleFactors" => [1, 2, 4, 8]}]}
      iex> GlamScribe.IIIFImage.plan("s", info, 512)
      {:size, "s/full/521,/0/default.jpg"}
      iex> {:tiles, {2006, 2958}, tiles} = GlamScribe.IIIFImage.plan("s", info, 1600)
      iex> {length(tiles), List.last(tiles)}
      {24, %{url: "s/3072,5120,939,795/470,/0/default.jpg", x: 1536, y: 2560, w: 470, h: 398}}
  """
  def plan(service, %{"width" => w, "height" => h} = info, max)
      when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    want = min(max, max(w, h))

    sizes =
      (info["sizes"] || [])
      |> Enum.filter(&(is_integer(&1["width"]) and is_integer(&1["height"])))
      |> Enum.sort_by(&max(&1["width"], &1["height"]))

    tile = info["tiles"] |> List.wrap() |> List.first()

    cond do
      big = Enum.find(sizes, &(max(&1["width"], &1["height"]) >= want * @near)) ->
        {:size, size_url(service, info, big["width"], big["height"])}

      is_map(tile) and is_integer(tile["width"]) and tile["width"] > 0 ->
        tiles(service, info, tile, want)

      sizes != [] ->
        s = List.last(sizes)
        {:size, size_url(service, info, s["width"], s["height"])}

      true ->
        {:size, "#{service}/full/#{if v3?(info), do: "max", else: "full"}/0/default.jpg"}
    end
  end

  def plan(_service, _info, _max), do: :none

  defp tiles(service, %{"width" => w, "height" => h} = info, tile, want) do
    tw = tile["width"]
    th = tile["height"] || tw

    factors =
      (tile["scaleFactors"] || [1]) |> Enum.filter(&(is_integer(&1) and &1 >= 1)) |> Enum.sort()

    factors = if factors == [], do: [1], else: factors
    count = fn f -> ceil(w / (tw * f)) * ceil(h / (th * f)) end
    # the coarsest scale still big enough, within the tile budget
    f = factors |> Enum.reverse() |> Enum.find(hd(factors), &(max(w, h) / &1 >= want * @near))

    f =
      Enum.find(
        [f | Enum.filter(factors, &(&1 > f))],
        List.last(factors),
        &(count.(&1) <= @max_tiles)
      )

    list =
      for y <- Range.new(0, h - 1, th * f), x <- Range.new(0, w - 1, tw * f) do
        rw = min(tw * f, w - x)
        rh = min(th * f, h - y)
        size = size_param(info, ceil(rw / f), ceil(rh / f))

        %{
          url: "#{service}/#{x},#{y},#{rw},#{rh}/#{size}/0/default.jpg",
          x: div(x, f),
          y: div(y, f),
          w: ceil(rw / f),
          h: ceil(rh / f)
        }
      end

    {:tiles, {ceil(w / f), ceil(h / f)}, list}
  end

  defp v3?(info), do: inspect(info["@context"]) =~ "image/3"
  defp size_param(info, w, h), do: if(v3?(info), do: "#{w},#{h}", else: "#{w},")

  defp size_url(service, info, w, h),
    do: "#{service}/full/#{size_param(info, w, h)}/0/default.jpg"

  defp info(service) do
    req = GlamScribe.HTTP.new(receive_timeout: 60_000, retry: :transient)

    case Req.get(req, url: "#{service}/info.json") do
      {:ok, %{status: 200, body: %{} = info}} -> {:ok, info}
      {:ok, %{status: 200, body: body}} when is_binary(body) -> Jason.decode(body)
      {:ok, %{status: s}} -> {:error, {:http, s, "#{service}/info.json"}}
      {:error, e} -> {:error, e}
    end
  end

  # The image (a StbImage, 3 channels) at about `max` px, from the plan:
  # `{:ok, img, {x, y}, scale}`: img is the part of the scaled image at
  # (x, y), and scale its pixels per full-size pixel. Given a region (full-
  # size `{x, y, w, h}`), only the tiles over it are fetched.
  defp level0(service, info, max, region \\ nil) do
    case plan(service, info, max) do
      {:size, url} ->
        with {:ok, bin} <- IIIF.fetch_image(url), {:ok, img} <- decode(bin) do
          {:ok, img, {0, 0}, elem(img.shape, 1) / info["width"]}
        end

      {:tiles, {sw, _} = size, tiles} ->
        k = sw / info["width"]
        tiles = over(tiles, region, k)

        origin =
          {tiles |> Enum.map(& &1.x) |> Enum.min(), tiles |> Enum.map(& &1.y) |> Enum.min()}

        tiles
        |> Enum.reduce_while({:ok, []}, fn t, {:ok, acc} ->
          with {:ok, bin} <- IIIF.fetch_image(t.url),
               {:ok, img} <- decode(bin) do
            {:cont, {:ok, [Map.put(t, :img, img) | acc]}}
          else
            err -> {:halt, err}
          end
        end)
        |> case do
          {:ok, decoded} -> {:ok, stitch(decoded, size, origin), origin, k}
          err -> err
        end

      :none ->
        {:error, :no_image_size}
    end
  end

  defp decode(bin) do
    case StbImage.read_binary(bin, channels: 3) do
      {:ok, img} -> {:ok, img}
      {:error, e} -> {:error, {:bad_image, e}}
    end
  end

  # Pixel work is done on the raw HWC bytes: the project's Nx has only its
  # pure-Elixir backend, far too slow for whole pages (resizing is
  # StbImage's, native).

  # the tiles over a region (in the scaled image's pixels), or all of them
  defp over(tiles, nil, _k), do: tiles

  defp over(tiles, {x, y, w, h}, k) do
    {x1, y1, x2, y2} = {x * k, y * k, (x + w) * k, (y + h) * k}
    Enum.filter(tiles, &(&1.x < x2 and &1.x + &1.w > x1 and &1.y < y2 and &1.y + &1.h > y1))
  end

  # the tiles side by side, row band by row band, from `origin` to the
  # stitched image's edge (a tile a pixel short is padded white)
  defp stitch(tiles, {sw, sh}, {ox, oy}) do
    w = (tiles |> Enum.map(&(&1.x + &1.w)) |> Enum.max() |> min(sw)) - ox
    h = (tiles |> Enum.map(&(&1.y + &1.h)) |> Enum.max() |> min(sh)) - oy

    rows =
      tiles
      |> Enum.group_by(& &1.y)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn {y, band} ->
        band = Enum.sort_by(band, & &1.x)
        band_h = band |> Enum.map(&elem(&1.img.shape, 0)) |> Enum.min() |> min(h - (y - oy))

        for r <- 0..(band_h - 1)//1 do
          row =
            for %{x: x, img: %{shape: {_, tw, _}, data: data}} <- band, into: <<>> do
              binary_part(data, r * tw * 3, min(tw, w - (x - ox)) * 3)
            end

          pad(row, w * 3)
        end
      end)

    rows = rows ++ List.duplicate(:binary.copy(<<255>>, w * 3), h - length(rows))
    StbImage.new(IO.iodata_to_binary(rows), {h, w, 3})
  end

  defp pad(row, n) when byte_size(row) >= n, do: binary_part(row, 0, n)
  defp pad(row, n), do: row <> :binary.copy(<<255>>, n - byte_size(row))

  defp crop(%StbImage{shape: {_, w, 3}, data: data}, x, y, cw, ch) do
    rows = for r <- y..(y + ch - 1)//1, do: binary_part(data, (r * w + x) * 3, cw * 3)
    StbImage.new(IO.iodata_to_binary(rows), {ch, cw, 3})
  end

  # shrink so the longest side is at most `max` (never enlarge)
  defp fit(%StbImage{shape: {h, w, _}} = img, max) when max(h, w) > max do
    s = max / max(h, w)
    StbImage.resize(img, max(round(h * s), 1), max(round(w * s), 1))
  end

  defp fit(img, _max), do: img

  @doc false
  # clockwise, as IIIF's rotation parameter
  def rotate(img, 0), do: img

  def rotate(%StbImage{shape: {h, w, 3}, data: data}, 180) do
    pixels = for <<p::binary-3 <- data>>, do: p
    StbImage.new(pixels |> Enum.reverse() |> IO.iodata_to_binary(), {h, w, 3})
  end

  # a quarter turn: each new row is an old column, read bottom up (90) or
  # top down from the right (270)
  def rotate(%StbImage{shape: {h, w, 3}, data: data}, deg) when deg in [90, 270] do
    {cols, ys} =
      if deg == 90, do: {0..(w - 1)//1, (h - 1)..0//-1}, else: {(w - 1)..0//-1, 0..(h - 1)//1}

    rows = for x <- cols, do: for(y <- ys, do: binary_part(data, (y * w + x) * 3, 3))
    StbImage.new(IO.iodata_to_binary(rows), {w, h, 3})
  end

  defp jpeg(img), do: StbImage.to_binary(img, :jpg)

  defp clamp(v, lo, hi), do: v |> max(lo) |> min(hi)
end
