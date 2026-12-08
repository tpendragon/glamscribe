defmodule GlamScribeWeb.AltoControllerTest do
  # the download limiter is global
  use GlamScribeWeb.ConnCase, async: false
  use GlamScribe.HTTPStub

  import GlamScribe.DatasetFixtures

  alias GlamScribe.{Repo, ResponseCache}
  alias GlamScribe.Export.PageZip
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribeWeb.DownloadLimiter

  doctest GlamScribe.Export.PageZip

  setup do
    ResponseCache.clear()
    item = insert_item()
    insert_pages(item)
    %{id: item.id}
  end

  defp header(conn, h), do: conn |> get_resp_header(h) |> List.first()
  defp cors?(conn), do: header(conn, "access-control-allow-origin") == "*"

  defp contents(xml) do
    ~r/CONTENT="([^"]*)"/ |> Regex.scan(xml) |> Enum.map(fn [_, c] -> c end)
  end

  defp set_page(id, index, changes) do
    Repo.get_by!(Page, item_id: id, canvas_index: index)
    |> Ecto.Changeset.change(changes)
    |> Repo.update!()
  end

  describe "GET /iiif/items/:id/canvas/:n/alto.xml" do
    test "the page's OCR as ALTO, its regions as blocks in full-size pixels", %{id: id} do
      conn = get(build_conn(), ~p"/iiif/items/#{id}/canvas/0/alto.xml")
      assert conn.status == 200
      assert header(conn, "content-type") == "application/xml; charset=utf-8"

      assert header(conn, "content-disposition") ==
               ~s(inline; filename="#{id}.canvas-0.alto.xml")

      assert cors?(conn)
      xml = conn.resp_body

      assert xml =~ ~s(xmlns="http://www.loc.gov/standards/alto/ns-v4#")

      assert xml =~
               ~s(<Page ID="page_1" PHYSICAL_IMG_NR="1" WIDTH="4000" HEIGHT="6000" LANG="el">)

      # the title region ([100, 100, 3900, 800] stored): the same box as its annotation
      assert xml =~ ~s(<TextBlock ID="b_1" HPOS="100" VPOS="100" WIDTH="3800" HEIGHT="700">)
      assert contents(xml) == ["Ἡ", "Καθημερινή", "Δεύτερη", "παράγραφος.", "1"]
      # our canvas, not the source's
      assert xml =~ url(~p"/iiif/items/#{id}/canvas/0")
    end

    test "a page read whole: one block covering it", %{id: id} do
      xml = build_conn() |> get(~p"/iiif/items/#{id}/canvas/1/alto.xml") |> response(200)
      assert xml =~ ~s(<TextBlock ID="b_1" HPOS="0" VPOS="0" WIDTH="3900" HEIGHT="6100">)
      assert contents(xml) == ["Σελίδα", "δύο."]
    end

    test "conditional GET", %{id: id} do
      path = ~p"/iiif/items/#{id}/canvas/0/alto.xml"
      etag = build_conn() |> get(path) |> header("etag")

      assert build_conn()
             |> put_req_header("if-none-match", etag)
             |> get(path)
             |> Map.get(:status) ==
               304
    end

    test "an unfinished canvas: an empty page", %{id: id} do
      set_page(id, 1, status: "offered")
      xml = build_conn() |> get(~p"/iiif/items/#{id}/canvas/1/alto.xml") |> response(200)
      assert xml =~ ~s(<Page ID="page_2" PHYSICAL_IMG_NR="2">)
      refute xml =~ "TextBlock"
    end

    test "404s", %{id: id} do
      for path <- [
            ~p"/iiif/items/nope/canvas/0/alto.xml",
            ~p"/iiif/items/#{id}/canvas/9/alto.xml",
            ~p"/iiif/items/#{id}/canvas/-1/alto.xml",
            ~p"/iiif/items/#{id}/canvas/x/alto.xml"
          ] do
        conn = get(build_conn(), path)
        assert json_response(conn, 404) == %{"error" => "not_found"}, path
        assert cors?(conn)
      end

      # hidden gold items don't exist for the public
      Repo.update_all(Item, set: [status: "gold"])
      assert get(build_conn(), ~p"/iiif/items/#{id}/canvas/0/alto.xml") |> json_response(404)
    end

    @tag :capture_log
    test "linked from the forked manifest's canvases", %{id: id} do
      # no source manifest to be had: the canvases come from the stored pages
      GlamScribe.HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
      m = build_conn() |> get(~p"/iiif/items/#{id}/manifest.json") |> json_response(200)

      assert %{
               "id" => alto,
               "type" => "Dataset",
               "label" => %{"en" => ["ALTO XML"]},
               "format" => "application/xml",
               "profile" => "http://www.loc.gov/standards/alto/ns-v4#"
             } = m["items"] |> hd() |> Map.fetch!("seeAlso") |> Enum.at(-2)

      assert alto == url(~p"/iiif/items/#{id}/canvas/0/alto.xml")
      assert build_conn() |> get(URI.parse(alto).path) |> response(200) =~ "<alto "
    end
  end

  describe "GET /items/:id/alto.zip" do
    defp unzip(body) do
      {:ok, files} = :zip.unzip(body, [:memory])
      Map.new(files, fn {name, xml} -> {to_string(name), xml} end)
    end

    test "every page with text, one ALTO file each, named by canvas number", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/alto.zip")
      assert conn.status == 200
      assert header(conn, "content-type") == "application/zip"
      assert header(conn, "content-disposition") == ~s(attachment; filename="#{id}.alto.zip")
      assert header(conn, "accept-ranges") == "bytes"
      assert cors?(conn)

      files = unzip(conn.resp_body)
      assert Map.keys(files) == ["0001.xml", "0002.xml"]

      # the same documents as the per-canvas route
      for {name, n} <- [{"0001.xml", 0}, {"0002.xml", 1}] do
        assert files[name] ==
                 build_conn() |> get(~p"/iiif/items/#{id}/canvas/#{n}/alto.xml") |> response(200)
      end

      # the scratch files are gone
      assert Path.wildcard(Path.join([System.tmp_dir!(), "glam_scribe_alto", "#{id}-*"])) == []
      # and the download slot is given back
      assert DownloadLimiter.usage() == %{total: 0, by_ip: %{}}
    end

    test "pages without text, and unfinished ones, are left out", %{id: id} do
      set_page(id, 0, status: "offered")
      set_page(id, 1, text: "", regions: [])

      files = build_conn() |> get(~p"/items/#{id}/alto.zip") |> response(200) |> unzip()
      assert files == %{}
    end

    test "conditional GET: no zip is built for a 304; a change makes a new ETag", %{id: id} do
      path = ~p"/items/#{id}/alto.zip"
      conn = get(build_conn(), path)
      etag = header(conn, "etag")
      assert etag =~ ~r/^"alto\d+-[0-9a-f]{32}"$/
      assert header(conn, "last-modified") =~ ~r/GMT$/

      c = build_conn() |> put_req_header("if-none-match", etag) |> get(path)
      assert c.status == 304 and c.resp_body == ""

      set_page(id, 1, text: "changed", updated_at: ~N[2030-01-01 00:00:00])
      assert build_conn() |> get(path) |> header("etag") != etag
    end

    test "byte ranges", %{id: id} do
      conn =
        build_conn() |> put_req_header("range", "bytes=0-3") |> get(~p"/items/#{id}/alto.zip")

      assert conn.status == 206
      # a zip's local file header signature
      assert conn.resp_body == <<"PK", 3, 4>>
    end

    test "429 while the client's download slots are taken", %{id: id} do
      GlamScribe.TestEnv.put_env(DownloadLimiter, per_ip: 1, total: 10)
      test = self()

      holder =
        spawn(fn ->
          {:ok, _ref} = DownloadLimiter.acquire("127.0.0.1")
          send(test, :holding)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :holding

      conn = get(build_conn(), ~p"/items/#{id}/alto.zip")
      assert json_response(conn, 429) == %{"error" => "too_many_downloads"}

      ref = Process.monitor(holder)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, ^holder, _}
      _ = :sys.get_state(DownloadLimiter)

      assert get(build_conn(), ~p"/items/#{id}/alto.zip").status == 200
    end

    test "404s", %{id: id} do
      conn = get(build_conn(), ~p"/items/nope/alto.zip")
      assert json_response(conn, 404) == %{"error" => "not_found"}
      assert cors?(conn)

      Repo.update_all(Item, set: [status: "gold"])
      assert get(build_conn(), ~p"/items/#{id}/alto.zip") |> json_response(404)
    end
  end

  test "/data documents both", %{conn: conn} do
    doc = conn |> get(~p"/data") |> html_response(200) |> LazyHTML.from_document()

    assert LazyHTML.query(doc, "#alto") |> Enum.count() == 1
    assert doc |> LazyHTML.query("#alto") |> LazyHTML.text() =~ "estimated"

    example = doc |> LazyHTML.query("#alto-example") |> LazyHTML.text()
    assert example =~ "/iiif/items/ITEM_ID/canvas/0/alto.xml"
    assert example =~ "/items/ITEM_ID/alto.zip"

    downloads = doc |> LazyHTML.query("#downloads") |> LazyHTML.text()
    assert downloads =~ "/items/<id>/alto.zip"
    assert downloads =~ "/canvas/<n>/alto.xml"
  end

  test "zip entry names" do
    assert PageZip.entry_name(0, :alto) == "0001.xml"
    assert PageZip.entry_name(41, :alto) == "0042.xml"
    assert PageZip.entry_name(12_344, :alto) == "12345.xml"
    assert PageZip.entry_name(12_344, :hocr) == "12345.html"
  end
end
