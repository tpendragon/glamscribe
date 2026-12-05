defmodule GlamScribe.IIIFTest do
  use ExUnit.Case, async: true

  alias GlamScribe.IIIF

  doctest GlamScribe.IIIF, only: [fit: 3, collections: 1]

  @uuid "4828355f-f1c0-4247-b71d-91ff79ed5db2"
  @fixtures Path.expand("../support/fixtures", __DIR__)

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()

  describe "manifest_url/1" do
    test "bare UUID → Figgy scanned_resources manifest" do
      assert IIIF.manifest_url(@uuid) ==
               "https://figgy.princeton.edu/concern/scanned_resources/#{@uuid}/manifest"

      assert IIIF.manifest_url("  #{@uuid}\n") =~ @uuid
    end

    test "digital-collections item URL → manifest" do
      assert IIIF.manifest_url("https://dpul.princeton.edu/catalog/#{@uuid}") ==
               "https://figgy.princeton.edu/concern/scanned_resources/#{@uuid}/manifest"
    end

    test "manifest URLs pass through unchanged" do
      url = "https://figgy.princeton.edu/concern/ephemera_folders/#{@uuid}/manifest"
      assert IIIF.manifest_url(url) == url

      assert IIIF.manifest_url("https://example.org/iiif/book1/manifest.json") ==
               "https://example.org/iiif/book1/manifest.json"
    end

    test "bad input raises" do
      for bad <- ["", "hello", "https://example.org/nothing", "4828355f-f1c0-4247"] do
        assert_raise ArgumentError, fn -> IIIF.manifest_url(bad) end
      end
    end
  end

  describe "parse/2 v2" do
    setup do: %{m: IIIF.parse(fixture("manifest_v2.json"), "https://x/manifest")}

    test "top-level fields", %{m: m} do
      assert m.id == @uuid
      assert m.manifest_url == "https://x/manifest"
      assert m.label == "ENA NS 38.12"
      assert m.viewing_direction == "right-to-left"

      assert m.metadata == %{
               "Title" => "ENA NS 38.12",
               "Language" => "Hebrew; Judeo-Arabic",
               "Member Of Collections" => "Cairo Geniza; Coins"
             }
    end

    test "canvases", %{m: m} do
      assert [c1, c2, c3] = m.canvases

      assert c1 == %{
               index: 0,
               canvas_id: "https://example.org/canvas/1",
               label: "1",
               width: 4000,
               height: 6000,
               image_service: "https://iiif.example.org/iiif/2/abc"
             }

      # service given as a list, label as @value
      assert %{index: 1, label: "2v", image_service: "https://iiif.example.org/iiif/2/def"} = c2
      # a canvas without images doesn't crash
      assert %{index: 2, image_service: nil, width: 100} = c3
    end
  end

  describe "parse/2 v3" do
    setup do: %{
            m: IIIF.parse(fixture("manifest_v3.json"), "https://example.org/iiif/book1/manifest")
          }

    test "top-level fields", %{m: m} do
      assert m.label == "Book One"
      assert m.viewing_direction == "left-to-right"
      assert m.metadata == %{"Language" => "English", "Date" => "1865"}
      # no UUID: a stable 16-hex-char hash of the id
      assert m.id =~ ~r/^[0-9a-f]{16}$/
      assert m.id == IIIF.parse(fixture("manifest_v3.json"), "other").id
    end

    test "canvases", %{m: m} do
      assert [c1, c2] = m.canvases

      assert c1 == %{
               index: 0,
               canvas_id: "https://example.org/iiif/book1/canvas/p1",
               label: "p. 1",
               width: 2000,
               height: 3000,
               image_service: "https://iiif.example.org/iiif/3/p1"
             }

      # v2-style service object (with @id) inside a v3 manifest
      assert %{index: 1, image_service: "https://iiif.example.org/iiif/2/p2", width: 2100} = c2
    end

    test "manifest without id falls back to the URL for the item id" do
      m = IIIF.parse(%{"items" => []}, "https://figgy.princeton.edu/concern/x/#{@uuid}/manifest")
      assert m.id == @uuid
      assert m.canvases == []
      assert m.metadata == %{}
    end

    test "a non-string label (e.g. a number) becomes a string" do
      assert IIIF.parse(%{"items" => [], "label" => 1925}, "https://x/manifest").label == "1925"
    end
  end

  describe "image_url/2 and region_url/3" do
    test "image_url" do
      assert IIIF.image_url("https://s/iiif/2/a") ==
               "https://s/iiif/2/a/full/!2000,2000/0/default.jpg"

      assert IIIF.image_url("s", 500) == "s/full/!500,500/0/default.jpg"
    end

    test "small regions are requested at full size (no upscaling)" do
      assert IIIF.region_url("s", [100, 200, 600, 900]) == "s/100,200,500,700/full/0/default.jpg"
      assert IIIF.region_url("s", [0, 0, 1600, 1600]) == "s/0,0,1600,1600/full/0/default.jpg"
    end

    test "large regions are capped at max on the longest side" do
      assert IIIF.region_url("s", [0, 0, 4000, 1000]) ==
               "s/0,0,4000,1000/!1600,1600/0/default.jpg"

      assert IIIF.region_url("s", [0, 0, 1000, 1601]) ==
               "s/0,0,1000,1601/!1600,1600/0/default.jpg"

      assert IIIF.region_url("s", [0, 0, 900, 900], 800) == "s/0,0,900,900/!800,800/0/default.jpg"
    end

    test "float coordinates are rounded" do
      assert IIIF.region_url("s", [10.4, 20.6, 110.4, 220.6]) ==
               "s/10,21,100,200/full/0/default.jpg"
    end

    test "degenerate regions get at least 1px" do
      assert IIIF.region_url("s", [5, 5, 5, 5]) == "s/5,5,1,1/full/0/default.jpg"
    end
  end
end

defmodule GlamScribe.IIIFHTTPTest do
  use ExUnit.Case, async: true
  use GlamScribe.HTTPStub

  alias GlamScribe.{HTTPStub, IIIF}

  @uuid "4828355f-f1c0-4247-b71d-91ff79ed5db2"
  @v2 Path.expand("../support/fixtures/manifest_v2.json", __DIR__)

  describe "resolve/1" do
    test "falls back from scanned_resources to ephemera_folders on 404" do
      test_pid = self()

      HTTPStub.stub(fn conn ->
        send(test_pid, {:get, conn.request_path})

        if String.contains?(conn.request_path, "scanned_resources"),
          do: Plug.Conn.send_resp(conn, 404, "nope"),
          else: Req.Test.json(conn, File.read!(@v2) |> Jason.decode!())
      end)

      assert {:ok, m} = IIIF.resolve(@uuid)

      assert m.manifest_url ==
               "https://figgy.princeton.edu/concern/ephemera_folders/#{@uuid}/manifest"

      assert length(m.canvases) == 3
      assert_received {:get, "/concern/scanned_resources/" <> _}
      assert_received {:get, "/concern/ephemera_folders/" <> _}
    end

    test "stops at the first hit" do
      test_pid = self()

      HTTPStub.stub(fn conn ->
        send(test_pid, {:get, conn.request_path})
        Req.Test.json(conn, File.read!(@v2) |> Jason.decode!())
      end)

      assert {:ok, _} = IIIF.resolve(@uuid)
      assert_received {:get, "/concern/scanned_resources/" <> _}
      refute_received {:get, "/concern/ephemera_folders/" <> _}
    end

    test "all 404 → :not_found; other errors stop the search" do
      HTTPStub.stub(&Plug.Conn.send_resp(&1, 404, ""))
      assert IIIF.resolve(@uuid) == {:error, :not_found}

      HTTPStub.stub(&Plug.Conn.send_resp(&1, 403, ""))
      assert IIIF.resolve(@uuid) == {:error, {:http, 403}}
    end

    test "non-Figgy manifest URLs are fetched directly; string bodies are decoded" do
      HTTPStub.stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.send_resp(200, File.read!(@v2))
      end)

      assert {:ok, %{label: "ENA NS 38.12"}} = IIIF.resolve("https://example.org/iiif/x/manifest")
    end
  end

  test "fetch_image/1 returns the image, or the error" do
    HTTPStub.stub(fn conn ->
      if conn.request_path =~ "missing",
        do: Plug.Conn.send_resp(conn, 404, ""),
        else: Plug.Conn.send_resp(conn, 200, <<0xFF, 0xD8, 1>>)
    end)

    assert {:ok, <<0xFF, 0xD8, 1>>} = IIIF.fetch_image("https://iiif.invalid/a.jpg")
    url = "https://iiif.invalid/missing.jpg"
    assert {:error, {:http, 404, ^url}} = IIIF.fetch_image(url)
  end

  test "transport errors are returned (manifests and images)" do
    HTTPStub.stub(&Req.Test.transport_error(&1, :econnrefused))

    assert {:error, %Req.TransportError{}} = IIIF.resolve("https://example.org/iiif/x/manifest")
    assert {:error, %Req.TransportError{}} = IIIF.fetch_image("https://iiif.invalid/down.jpg")
  end
end

defmodule GlamScribe.IIIFImageCacheTest do
  # turns the image cache on (app env: off under test)
  use ExUnit.Case, async: false
  use GlamScribe.HTTPStub

  alias GlamScribe.{HTTPStub, IIIF}

  setup do
    dir = Path.join(System.tmp_dir!(), "glam_scribe_cache_#{System.unique_integer([:positive])}")
    GlamScribe.TestEnv.put_env(:image_cache, dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{cache_dir: dir}
  end

  test "cache_path/1 is stable, content-addressed, and under cache_dir", %{cache_dir: dir} do
    url = "https://s/iiif/2/a/full/!2000,2000/0/default.jpg"
    p = IIIF.cache_path(url)
    assert p == IIIF.cache_path(url)
    refute p == IIIF.cache_path(url <> "?x")

    h = :crypto.hash(:sha256, url) |> Base.encode16(case: :lower)
    assert p == Path.join([dir, binary_part(h, 0, 2), h <> ".jpg"])
  end

  test "fetch_image/1 downloads once, then serves from the disk cache" do
    test_pid = self()

    HTTPStub.stub(fn conn ->
      send(test_pid, :hit)
      Plug.Conn.send_resp(conn, 200, <<0xFF, 0xD8, 1, 2, 3>>)
    end)

    url = IIIF.image_url("https://iiif.invalid/iiif/2/a")
    assert {:ok, <<0xFF, 0xD8, 1, 2, 3>>} = IIIF.fetch_image(url)
    assert {:ok, <<0xFF, 0xD8, 1, 2, 3>>} = IIIF.fetch_image(url)
    assert_received :hit
    refute_received :hit
    assert File.exists?(IIIF.cache_path(url))
  end

  test "errors are not cached" do
    HTTPStub.stub(&Plug.Conn.send_resp(&1, 404, ""))
    url = "https://iiif.invalid/missing.jpg"
    assert {:error, {:http, 404, ^url}} = IIIF.fetch_image(url)
    refute File.exists?(IIIF.cache_path(url))
  end
end
