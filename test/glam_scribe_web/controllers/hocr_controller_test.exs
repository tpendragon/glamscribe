defmodule GlamScribeWeb.HocrControllerTest do
  # the download limiter is global
  use GlamScribeWeb.ConnCase, async: false
  use GlamScribe.HTTPStub

  import GlamScribe.DatasetFixtures

  alias GlamScribe.{Repo, ResponseCache}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribeWeb.DownloadLimiter

  setup do
    ResponseCache.clear()
    item = insert_item()
    insert_pages(item)
    %{id: item.id}
  end

  defp header(conn, h), do: conn |> get_resp_header(h) |> List.first()
  defp cors?(conn), do: header(conn, "access-control-allow-origin") == "*"

  defp pars(html) do
    html |> LazyHTML.from_document() |> LazyHTML.query(".ocr_par") |> Enum.map(&LazyHTML.text/1)
  end

  defp title(html, selector) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("title")
  end

  defp set_page(id, index, changes) do
    Repo.get_by!(Page, item_id: id, canvas_index: index)
    |> Ecto.Changeset.change(changes)
    |> Repo.update!()
  end

  describe "GET /iiif/items/:id/canvas/:n/hocr.html" do
    test "the page's OCR as hOCR, its regions as areas in full-size pixels", %{id: id} do
      conn = get(build_conn(), ~p"/iiif/items/#{id}/canvas/0/hocr.html")
      assert conn.status == 200
      assert header(conn, "content-type") == "text/html; charset=utf-8"

      assert header(conn, "content-disposition") ==
               ~s(inline; filename="#{id}.canvas-0.hocr.html")

      assert cors?(conn)
      html = conn.resp_body

      # well-formed XML
      {_doc, []} = html |> :binary.bin_to_list() |> :xmerl_scan.string(quiet: true)

      assert html =~ ~s(<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="el" lang="el">)
      assert [page] = title(html, ".ocr_page")
      # the full-size image from the page's IIIF image service
      service = Repo.get_by!(Page, item_id: id, canvas_index: 0).image_service

      assert page ==
               ~s(image "#{service}/full/4000,6000/0/default.jpg"; bbox 0 0 4000 6000; ppageno 0)

      # the title region ([100, 100, 3900, 800] stored): the same box as its annotation
      assert hd(title(html, ".ocr_carea")) == "bbox 100 100 3900 800"
      assert pars(html) == ["Ἡ Καθημερινή", "Δεύτερη παράγραφος.", "1"]
      assert title(html, ".ocr_carea") == title(html, ".ocr_par")
      refute html =~ "ocrx_word"
      # our canvas in the title, not the source's
      assert html =~ "<title>OCR of #{url(~p"/iiif/items/#{id}/canvas/0")}</title>"
    end

    test "a page read whole: one area covering it", %{id: id} do
      html = build_conn() |> get(~p"/iiif/items/#{id}/canvas/1/hocr.html") |> response(200)
      assert title(html, ".ocr_carea") == ["bbox 0 0 3900 6100"]
      assert pars(html) == ["Σελίδα δύο."]
    end

    test "conditional GET", %{id: id} do
      path = ~p"/iiif/items/#{id}/canvas/0/hocr.html"
      etag = build_conn() |> get(path) |> header("etag")

      assert build_conn()
             |> put_req_header("if-none-match", etag)
             |> get(path)
             |> Map.get(:status) == 304
    end

    test "an unfinished canvas: an empty page", %{id: id} do
      set_page(id, 1, status: "offered")
      html = build_conn() |> get(~p"/iiif/items/#{id}/canvas/1/hocr.html") |> response(200)
      assert title(html, ".ocr_page") == ["ppageno 1"]
      refute html =~ ~s(class="ocr_carea")
    end

    test "404s", %{id: id} do
      for path <- [
            ~p"/iiif/items/nope/canvas/0/hocr.html",
            ~p"/iiif/items/#{id}/canvas/9/hocr.html",
            ~p"/iiif/items/#{id}/canvas/-1/hocr.html",
            ~p"/iiif/items/#{id}/canvas/x/hocr.html"
          ] do
        conn = get(build_conn(), path)
        assert json_response(conn, 404) == %{"error" => "not_found"}, path
        assert cors?(conn)
      end

      Repo.update_all(Item, set: [status: "gold"])
      assert get(build_conn(), ~p"/iiif/items/#{id}/canvas/0/hocr.html") |> json_response(404)
    end

    @tag :capture_log
    test "linked from the forked manifest's canvases, after the ALTO", %{id: id} do
      GlamScribe.HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
      m = build_conn() |> get(~p"/iiif/items/#{id}/manifest.json") |> json_response(200)

      assert [%{"label" => %{"en" => ["ALTO XML"]}}, hocr] =
               m["items"] |> hd() |> Map.fetch!("seeAlso") |> Enum.take(-2)

      assert %{
               "id" => link,
               "type" => "Dataset",
               "label" => %{"en" => ["hOCR"]},
               "format" => "text/vnd.hocr+html",
               "profile" => "http://kba.github.io/hocr-spec/1.2/"
             } = hocr

      assert link == url(~p"/iiif/items/#{id}/canvas/0/hocr.html")
      assert build_conn() |> get(URI.parse(link).path) |> response(200) =~ "ocr_page"
    end
  end

  describe "GET /items/:id/hocr.zip" do
    defp unzip(body) do
      {:ok, files} = :zip.unzip(body, [:memory])
      Map.new(files, fn {name, html} -> {to_string(name), html} end)
    end

    test "every page with text, one hOCR file each, named by canvas number", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/hocr.zip")
      assert conn.status == 200
      assert header(conn, "content-type") == "application/zip"
      assert header(conn, "content-disposition") == ~s(attachment; filename="#{id}.hocr.zip")
      assert header(conn, "accept-ranges") == "bytes"
      assert cors?(conn)

      files = unzip(conn.resp_body)
      assert Map.keys(files) == ["0001.html", "0002.html"]

      for {name, n} <- [{"0001.html", 0}, {"0002.html", 1}] do
        assert files[name] ==
                 build_conn() |> get(~p"/iiif/items/#{id}/canvas/#{n}/hocr.html") |> response(200)
      end

      assert Path.wildcard(Path.join([System.tmp_dir!(), "glam_scribe_hocr", "#{id}-*"])) == []
      assert DownloadLimiter.usage() == %{total: 0, by_ip: %{}}
    end

    test "pages without text, and unfinished ones, are left out", %{id: id} do
      set_page(id, 0, status: "offered")
      set_page(id, 1, text: "", regions: [])

      assert build_conn() |> get(~p"/items/#{id}/hocr.zip") |> response(200) |> unzip() == %{}
    end

    test "conditional GET: its own ETag; a change makes a new one", %{id: id} do
      path = ~p"/items/#{id}/hocr.zip"
      conn = get(build_conn(), path)
      etag = header(conn, "etag")
      assert etag =~ ~r/^"hocr\d+-[0-9a-f]{32}"$/
      assert header(conn, "last-modified") =~ ~r/GMT$/

      # not the ALTO zip's, though built from the same records
      alto = build_conn() |> get(~p"/items/#{id}/alto.zip") |> header("etag")
      assert alto != etag

      assert build_conn()
             |> put_req_header("if-none-match", alto)
             |> get(path)
             |> Map.get(:status) == 200

      c = build_conn() |> put_req_header("if-none-match", etag) |> get(path)
      assert c.status == 304 and c.resp_body == ""

      set_page(id, 1, text: "changed", updated_at: ~N[2030-01-01 00:00:00])
      assert build_conn() |> get(path) |> header("etag") != etag
    end

    test "byte ranges", %{id: id} do
      conn =
        build_conn() |> put_req_header("range", "bytes=0-3") |> get(~p"/items/#{id}/hocr.zip")

      assert conn.status == 206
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

      conn = get(build_conn(), ~p"/items/#{id}/hocr.zip")
      assert json_response(conn, 429) == %{"error" => "too_many_downloads"}

      ref = Process.monitor(holder)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, ^holder, _}
      _ = :sys.get_state(DownloadLimiter)

      assert get(build_conn(), ~p"/items/#{id}/hocr.zip").status == 200
    end

    test "404s", %{id: id} do
      conn = get(build_conn(), ~p"/items/nope/hocr.zip")
      assert json_response(conn, 404) == %{"error" => "not_found"}
      assert cors?(conn)

      Repo.update_all(Item, set: [status: "gold"])
      assert get(build_conn(), ~p"/items/#{id}/hocr.zip") |> json_response(404)
    end
  end

  test "/data documents both", %{conn: conn} do
    doc = conn |> get(~p"/data") |> html_response(200) |> LazyHTML.from_document()

    assert LazyHTML.query(doc, "#hocr") |> Enum.count() == 1
    assert doc |> LazyHTML.query("#hocr") |> LazyHTML.text() =~ "Region boxes only"

    example = doc |> LazyHTML.query("#hocr-example") |> LazyHTML.text()
    assert example =~ "/iiif/items/ITEM_ID/canvas/0/hocr.html"
    assert example =~ "/items/ITEM_ID/hocr.zip"
    assert example =~ ~s(<div class="ocr_page")

    downloads = doc |> LazyHTML.query("#downloads") |> LazyHTML.text()
    assert downloads =~ "/items/<id>/hocr.zip"
    assert downloads =~ "/canvas/<n>/hocr.html"
    assert downloads =~ "region boxes only"
  end
end
