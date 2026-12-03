defmodule GlamScribe.IIIFImageTest do
  use ExUnit.Case, async: true
  use GlamScribe.HTTPStub

  alias GlamScribe.IIIFImage

  doctest GlamScribe.IIIFImage

  # a 400 x 600 page, a colour per quadrant
  @w 400
  @h 600
  @colours %{tl: [255, 0, 0], tr: [0, 0, 255], bl: [0, 160, 0], br: [255, 255, 0]}

  defp page do
    q = fn c, h, w -> Nx.tensor(c, type: :u8) |> Nx.broadcast({h, w, 3}, axes: [2]) end
    top = Nx.concatenate([q.(@colours.tl, 300, 200), q.(@colours.tr, 300, 200)], axis: 1)
    bottom = Nx.concatenate([q.(@colours.bl, 300, 200), q.(@colours.br, 300, 200)], axis: 1)
    Nx.concatenate([top, bottom], axis: 0)
  end

  defp png(t), do: t |> StbImage.from_nx() |> StbImage.to_binary(:png)

  defp scaled(t, h, w), do: t |> StbImage.from_nx() |> StbImage.resize(h, w) |> StbImage.to_nx()

  # a level 0 server (Image API 2): one listed size and 128 px tiles; every
  # request is sent to the test as {:http, path}
  defp level0(info_extra \\ %{}) do
    test = self()
    img = page()

    info =
      Map.merge(
        %{
          "@context" => "http://iiif.io/api/image/2/context.json",
          "width" => @w,
          "height" => @h,
          "sizes" => [%{"width" => 100, "height" => 150}],
          "tiles" => [%{"width" => 128, "scaleFactors" => [1, 2, 4]}]
        },
        info_extra
      )

    GlamScribe.HTTPStub.stub(fn conn ->
      path = conn.request_path
      send(test, {:http, path})

      case String.split(path, "/", trim: true) do
        ["svc", "info.json"] ->
          Req.Test.json(conn, info)

        ["svc", "full", "100,", "0", "default.jpg"] ->
          Plug.Conn.send_resp(conn, 200, png(scaled(img, 150, 100)))

        ["svc", region, size, "0", "default.jpg"] ->
          with [x, y, w, h] <- region |> String.split(",") |> Enum.map(&Integer.parse/1),
               {ow, ""} <- Integer.parse(String.trim_trailing(size, ",")) do
            [{x, _}, {y, _}, {w, _}, {h, _}] = [x, y, w, h]
            tile = Nx.slice(img, [y, x, 0], [h, w, 3])
            Plug.Conn.send_resp(conn, 200, png(scaled(tile, round(h * ow / w), ow)))
          else
            _ -> Plug.Conn.send_resp(conn, 404, "")
          end

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp decode(jpg) do
    {:ok, img} = StbImage.read_binary(jpg)
    {img.shape, StbImage.to_nx(img)}
  end

  # the colour at (x, y) is near `c` (JPEG)
  defp at?(t, x, y, c) do
    px = t |> Nx.slice([y, x, 0], [1, 1, 3]) |> Nx.to_flat_list()
    Enum.zip(px, c) |> Enum.all?(fn {a, b} -> abs(a - b) < 40 end)
  end

  test "a server that makes any size costs one request" do
    GlamScribe.HTTPStub.stub(fn conn ->
      send(self(), {:http, conn.request_path})
      Plug.Conn.send_resp(conn, 200, png(page()))
    end)

    assert {:ok, bin} = IIIFImage.fetch("https://h.edu/svc", 512)
    assert {{600, 400, 3}, _} = decode(bin)
  end

  test "a level 0 server: a listed size when it's big enough" do
    level0()
    assert {:ok, bin} = IIIFImage.fetch("https://h.edu/svc", 150)
    assert {{150, 100, 3}, _} = decode(bin)
    assert_received {:http, "/svc/full/!150,150/0/default.jpg"}
    assert_received {:http, "/svc/info.json"}
    assert_received {:http, "/svc/full/100,/0/default.jpg"}
  end

  test "bigger than any listed size: the tiles stitched, scaled and turned here" do
    level0()
    assert {:ok, bin} = IIIFImage.fetch("https://h.edu/svc", 600)
    assert {{600, 400, 3}, t} = decode(bin)
    assert at?(t, 50, 50, @colours.tl) and at?(t, 350, 50, @colours.tr)
    assert at?(t, 50, 550, @colours.bl) and at?(t, 350, 550, @colours.br)
    # 4 x 5 tiles of 128 px at full scale, the edge ones cut to the image
    assert_received {:http, "/svc/384,512,16,88/16,/0/default.jpg"}

    # a smaller size from the same tiles (half scale), turned a quarter
    assert {:ok, bin} = IIIFImage.fetch("https://h.edu/svc", 300, 90)
    assert {{200, 300, 3}, t} = decode(bin)
    # clockwise: the bottom-left quadrant comes to the top left
    assert at?(t, 20, 20, @colours.bl) and at?(t, 280, 20, @colours.tl)
    assert at?(t, 20, 180, @colours.br) and at?(t, 280, 180, @colours.tr)

    assert {:ok, bin} = IIIFImage.fetch("https://h.edu/svc", 300, 180)
    assert {_, t} = decode(bin)
    assert at?(t, 20, 20, @colours.br)
    assert {:ok, bin} = IIIFImage.fetch("https://h.edu/svc", 300, 270)
    assert {{200, 300, 3}, t} = decode(bin)
    assert at?(t, 20, 20, @colours.tr)
  end

  test "a tile a pixel short of its place is padded, not misaligned" do
    test = self()

    GlamScribe.HTTPStub.stub(fn conn ->
      case String.split(conn.request_path, "/", trim: true) do
        ["svc", "info.json"] ->
          Req.Test.json(conn, %{"width" => 20, "height" => 10, "tiles" => [%{"width" => 10}]})

        # the left tile comes back 9 px wide (a server rounding down)
        ["svc", "0,0,10,10" | _] ->
          send(test, :left)

          Plug.Conn.send_resp(
            conn,
            200,
            png(Nx.broadcast(Nx.tensor([0, 0, 0], type: :u8), {10, 9, 3}, axes: [2]))
          )

        ["svc", "10,0,10,10" | _] ->
          Plug.Conn.send_resp(
            conn,
            200,
            png(Nx.broadcast(Nx.tensor([0, 0, 255], type: :u8), {10, 10, 3}, axes: [2]))
          )

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    assert {:ok, bin} = IIIFImage.fetch("https://h.edu/svc", 20)
    assert_received :left
    assert {{10, 20, 3}, t} = decode(bin)
    assert at?(t, 3, 5, [0, 0, 0]) and at?(t, 16, 5, [0, 0, 255])
  end

  test "a region the server won't cut is cut here" do
    level0()
    # the top-right quadrant, at most 100 px
    assert {:ok, bin} = IIIFImage.fetch_region("https://h.edu/svc", [200, 0, 400, 300], 100)
    assert {{100, 67, 3}, t} = decode(bin)
    assert at?(t, 30, 50, @colours.tr)

    # at full size (from the full-scale tiles), turned
    assert {:ok, bin} = IIIFImage.fetch_region("https://h.edu/svc", [0, 300, 200, 600], 1600, 180)
    assert {{300, 200, 3}, t} = decode(bin)
    assert at?(t, 100, 150, @colours.bl)
  end

  test "Image API 3 sizes and the fallbacks" do
    v3 = %{
      "@context" => "http://iiif.io/api/image/3/context.json",
      "width" => 100,
      "height" => 200
    }

    assert IIIFImage.plan("s", Map.put(v3, "sizes", [%{"width" => 50, "height" => 100}]), 100) ==
             {:size, "s/full/50,100/0/default.jpg"}

    assert IIIFImage.plan("s", v3, 100) == {:size, "s/full/max/0/default.jpg"}

    assert IIIFImage.plan("s", Map.delete(v3, "@context"), 100) ==
             {:size, "s/full/full/0/default.jpg"}

    # too-small sizes and no tiles: the largest
    assert IIIFImage.plan("s", Map.put(v3, "sizes", [%{"width" => 5, "height" => 10}]), 100) ==
             {:size, "s/full/5,10/0/default.jpg"}

    assert IIIFImage.plan("s", %{"width" => 0}, 100) == :none

    # tiles: no height means square, a tile budget, junk scale factors
    big = Map.merge(v3, %{"width" => 40_000, "height" => 40_000})

    {:tiles, _, tiles} =
      IIIFImage.plan(
        "s",
        Map.put(big, "tiles", [%{"width" => 256, "scaleFactors" => [1, 2, 64]}]),
        40_000
      )

    assert length(tiles) <= 120

    assert {:tiles, {100, 200}, [_ | _]} =
             IIIFImage.plan(
               "s",
               Map.put(v3, "tiles", [%{"width" => 64, "scaleFactors" => ["x"]}]),
               400
             )
  end

  test "failures that aren't a refused size are the caller's error" do
    GlamScribe.HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 503, "") end)
    assert {:error, {:http, 503, _}} = IIIFImage.fetch("https://h.edu/svc", 100)

    assert {:error, {:http, 503, _}} =
             IIIFImage.fetch_region("https://h.edu/svc", [0, 0, 10, 10], 100)

    # refused, and no info.json
    GlamScribe.HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    assert {:error, {:http, 404, "https://h.edu/svc/info.json"}} =
             IIIFImage.fetch("https://h.edu/svc", 100)

    # an info.json with no dimensions; one sent as text; a listed size that isn't an image
    for {info, want} <- [
          {~s({"width": 0}), {:error, :no_image_size}},
          {~s({"width": 10, "height": 10, "sizes": [{"width": 10, "height": 10}]}),
           {:error, {:bad_image, :anything}}}
        ] do
      GlamScribe.HTTPStub.stub(fn conn ->
        case conn.request_path do
          "/svc/info.json" ->
            conn
            |> Plug.Conn.put_resp_content_type("text/plain")
            |> Plug.Conn.send_resp(200, info)

          "/svc/full/10,/0/default.jpg" ->
            Plug.Conn.send_resp(conn, 200, "not an image")

          _ ->
            Plug.Conn.send_resp(conn, 404, "")
        end
      end)

      case want do
        {:error, {:bad_image, _}} ->
          assert {:error, {:bad_image, _}} = IIIFImage.fetch("https://h.edu/svc", 100)

        _ ->
          assert IIIFImage.fetch("https://h.edu/svc", 100) == want
      end
    end

    # a region from a server that won't cut it and doesn't say its size, or has no info.json
    GlamScribe.HTTPStub.stub(fn conn ->
      case conn.request_path do
        "/svc/info.json" -> Req.Test.json(conn, %{"height" => 10})
        _ -> Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    assert IIIFImage.fetch_region("https://h.edu/svc", [0, 0, 5, 5], 100) ==
             {:error, :no_image_size}

    GlamScribe.HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    assert {:error, {:http, 404, _}} =
             IIIFImage.fetch_region("https://h.edu/svc", [0, 0, 5, 5], 100)

    # a tile that fails
    level0(%{"sizes" => []})

    GlamScribe.HTTPStub.stub(fn conn ->
      case conn.request_path do
        "/svc/info.json" ->
          Req.Test.json(conn, %{"width" => 300, "height" => 300, "tiles" => [%{"width" => 128}]})

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    assert {:error, {:http, 404, _}} = IIIFImage.fetch("https://h.edu/svc", 300)
    # a transport error on info.json
    GlamScribe.HTTPStub.stub(fn conn ->
      if conn.request_path == "/svc/info.json",
        do: Req.Test.transport_error(conn, :econnrefused),
        else: Plug.Conn.send_resp(conn, 404, "")
    end)

    assert {:error, %Req.TransportError{}} = IIIFImage.fetch("https://h.edu/svc", 100)
  end
end
