defmodule GlamScribeWeb.DownloadControllerTest do
  # app env (collection resolver) and the global Req stub: not async
  use GlamScribeWeb.ConnCase, async: false
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import Ecto.Query, only: [from: 2]
  import GlamScribe.DatasetFixtures

  alias GlamScribe.{CollectionExports, JSONSchema, Repo, ResponseCache}
  alias GlamScribe.IIIF.ManifestStore
  alias GlamScribe.Library.{Collection, CollectionItem, Page}
  alias GlamScribe.Workers.ExportCollection
  alias GlamScribeWeb.{DownloadLimiter, SendProbe}

  doctest GlamScribeWeb.Freshness
  doctest GlamScribeWeb.DataLinks
  doctest GlamScribeWeb.FileResponse
  doctest GlamScribeWeb.ClientIP

  @schema "../../../priv/static/schema/glam_scribe.page.v2.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  setup do
    ResponseCache.clear()
    ManifestStore.clear_failures()
    item = insert_item()
    insert_pages(item)
    %{item: item, id: item.id}
  end

  defp cors?(conn), do: get_resp_header(conn, "access-control-allow-origin") == ["*"]
  defp header(conn, h), do: conn |> get_resp_header(h) |> List.first()

  defp assert_conditional(path) do
    conn = get(build_conn(), path)
    assert conn.status == 200
    etag = header(conn, "etag")
    last_modified = header(conn, "last-modified")
    assert etag =~ ~r/^"[A-Za-z0-9_-]+"$/
    assert last_modified =~ ~r/GMT$/
    assert header(conn, "cache-control") =~ "public"

    # same ETag (also in a list, also weak) → 304 with an empty body
    for inm <- [etag, ~s("nope", #{etag}), "W/" <> etag, "*"] do
      c = build_conn() |> put_req_header("if-none-match", inm) |> get(path)
      assert c.status == 304, "If-None-Match #{inm}"
      assert c.resp_body == ""
      assert header(c, "etag") == etag
      assert cors?(c)
    end

    assert build_conn()
           |> put_req_header("if-none-match", ~s("stale"))
           |> get(path)
           |> Map.get(:status) == 200

    # If-Modified-Since, honoured only without If-None-Match
    assert build_conn()
           |> put_req_header("if-modified-since", last_modified)
           |> get(path)
           |> Map.get(:status) == 304

    assert build_conn()
           |> put_req_header("if-modified-since", "Mon, 01 Jan 2001 00:00:00 GMT")
           |> get(path)
           |> Map.get(:status) == 200

    assert build_conn()
           |> put_req_header("if-modified-since", "garbage")
           |> get(path)
           |> Map.get(:status) == 200

    assert build_conn()
           |> put_req_header("if-modified-since", last_modified)
           |> put_req_header("if-none-match", ~s("stale"))
           |> get(path)
           |> Map.get(:status) == 200

    conn
  end

  describe "GET /items/:id/pages.jsonl" do
    test "page/2 records, valid against the schema", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/pages.jsonl")
      assert conn.status == 200
      assert header(conn, "content-type") == "application/x-ndjson; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="#{id}.jsonl")
      assert cors?(conn)
      assert header(conn, "access-control-expose-headers") =~ "etag"

      lines = String.split(conn.resp_body, "\n", trim: true)
      assert length(lines) == 2

      for line <- lines do
        record = Jason.decode!(line)
        assert record["schema"] == "glam_scribe.page/2"
        assert JSONSchema.validate(@schema, record) == :ok
      end

      refute conn.resp_body =~ "alice"
    end

    test("conditional GET", %{id: id}, do: assert_conditional(~p"/items/#{id}/pages.jsonl"))

    test "ETag changes when a page changes", %{id: id} do
      etag = build_conn() |> get(~p"/items/#{id}/pages.jsonl") |> header("etag")

      Repo.get_by!(Page, item_id: id, canvas_index: 1)
      |> Ecto.Changeset.change(text: "new text", updated_at: ~N[2030-01-01 00:00:00])
      |> Repo.update!()

      conn =
        build_conn() |> put_req_header("if-none-match", etag) |> get(~p"/items/#{id}/pages.jsonl")

      assert conn.status == 200
      assert header(conn, "etag") != etag
      assert header(conn, "last-modified") == "Tue, 01 Jan 2030 00:00:00 GMT"
    end

    test "404 for unknown items, with CORS" do
      conn = get(build_conn(), ~p"/items/nope/pages.jsonl")
      assert json_response(conn, 404) == %{"error" => "not_found"}
      assert cors?(conn)
    end
  end

  describe "GET /items/:id/text.txt" do
    test "plain text attachment", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/text.txt")
      assert conn.status == 200
      assert header(conn, "content-type") == "text/plain; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="#{id}.txt")
      assert cors?(conn)
      assert conn.resp_body =~ "Ἡ Καθημερινή"
    end

    test("conditional GET", %{id: id}, do: assert_conditional(~p"/items/#{id}/text.txt"))

    test "404" do
      assert get(build_conn(), ~p"/items/nope/text.txt") |> json_response(404)
    end
  end

  describe "GET /items/:id/annotations.json" do
    test "W3C AnnotationCollection", %{id: id} do
      conn = get(build_conn(), ~p"/items/#{id}/annotations.json")
      assert conn.status == 200

      assert header(conn, "content-type") ==
               ~s(application/ld+json; profile="http://www.w3.org/ns/anno.jsonld")

      assert header(conn, "content-disposition") ==
               ~s(attachment; filename="#{id}.annotations.json")

      assert cors?(conn)

      body = Jason.decode!(conn.resp_body)
      assert body["type"] == "AnnotationCollection"
      assert body["id"] == url(~p"/items/#{id}/annotations.json")
      assert body["total"] == 4

      assert hd(body["first"]["items"])["target"] ==
               url(~p"/iiif/items/#{id}/canvas/0") <> "#xywh=100,100,3800,700"
    end

    test("conditional GET", %{id: id}, do: assert_conditional(~p"/items/#{id}/annotations.json"))

    test "404" do
      assert get(build_conn(), ~p"/items/nope/annotations.json") |> json_response(404)
    end
  end

  describe "collections" do
    setup %{id: id} do
      dir =
        Path.join(System.tmp_dir!(), "glam_scribe_exports_#{System.unique_integer([:positive])}")

      GlamScribe.TestEnv.put_env(:collection_exports_dir, dir)
      on_exit(fn -> File.rm_rf(dir) end)

      other = insert_item(id: "other-item", manifest_url: "https://example.org/m2", route: %{})
      Repo.insert!(%Page{item_id: other.id, canvas_index: 0, status: "done", text: "other"})

      c =
        Repo.insert!(%Collection{
          slug: "greek-papers",
          title: "Greek papers",
          filter: "Greek papers",
          source_url: "https://digital-collections.princeton.edu/collections/greek-papers"
        })

      for item_id <- [id, other.id],
          do: Repo.insert!(%CollectionItem{collection_id: c.id, item_id: item_id})

      %{collection: c}
    end

    defp gz_bytes(export),
      do: CollectionExports.dir() |> Path.join(export.gz.key) |> File.read!()

    defp exported(c) do
      {:ok, export} = CollectionExports.generate(c)
      export
    end

    defp with_limits(limits), do: GlamScribe.TestEnv.put_env(DownloadLimiter, limits)

    # a process holding a download slot for `ip` until told to stop
    defp hold_slot(ip) do
      test = self()

      pid =
        spawn(fn ->
          {:ok, _ref} = DownloadLimiter.acquire(ip)
          send(test, :holding)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :holding
      pid
    end

    defp stop_holder(pid) do
      ref = Process.monitor(pid)
      send(pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      # the limiter has handled the holder's DOWN before our call
      _ = :sys.get_state(DownloadLimiter)
    end

    test "unknown collection is 404" do
      conn = get(build_conn(), ~p"/collections/nope/pages.jsonl")
      assert json_response(conn, 404)
      assert cors?(conn)
      assert get(build_conn(), ~p"/collections/nope/pages.jsonl.gz") |> json_response(404)
    end

    test "before the first export: 202 + Retry-After, and generation is requested",
         %{collection: c} do
      conn = get(build_conn(), ~p"/collections/greek-papers/pages.jsonl")
      assert conn.status == 202
      assert header(conn, "retry-after") == "30"
      assert header(conn, "cache-control") == "no-store"
      assert cors?(conn)
      assert json_response(conn, 202)["status"] == "generating"

      assert_enqueued(worker: ExportCollection, args: %{collection_id: c.id})

      # asking again doesn't stack jobs
      get(build_conn(), ~p"/collections/greek-papers/pages.jsonl.gz")
      assert length(all_enqueued(worker: ExportCollection)) == 1

      # once the job ran, the file is served
      assert :ok = perform_job(ExportCollection, %{collection_id: c.id})
      assert get(build_conn(), ~p"/collections/greek-papers/pages.jsonl").status == 200
    end

    test "a client that doesn't take gzip gets it decompressed as it's sent: every finished page, schema-valid",
         %{id: id, collection: c} do
      export = exported(c)

      conn = get(build_conn(), ~p"/collections/greek-papers/pages.jsonl")
      assert conn.status == 200
      assert conn.state == :chunked
      assert header(conn, "content-type") == "application/x-ndjson; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="greek-papers.jsonl")
      assert header(conn, "content-encoding") == nil
      assert header(conn, "vary") =~ "accept-encoding"
      assert header(conn, "accept-ranges") == "none"
      assert header(conn, "x-records") == "3"
      assert header(conn, "cache-control") == "public, max-age=300"
      assert header(conn, "etag") == ~s("#{binary_part(export.jsonl.sha256, 0, 32)}")

      assert header(conn, "last-modified") ==
               GlamScribeWeb.Freshness.http_date(export.generated_at)

      assert cors?(conn)
      assert header(conn, "access-control-expose-headers") =~ "content-range"
      assert byte_size(conn.resp_body) == export.jsonl.bytes

      records = conn.resp_body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      assert Enum.map(records, & &1["record_id"]) == ["#{id}/0", "#{id}/1", "other-item/0"]
      for r <- records, do: assert(JSONSchema.validate(@schema, r) == :ok)
      refute conn.resp_body =~ "alice"
    end

    test "a client that takes gzip gets the stored file, gzip-encoded, with ranges", %{
      collection: c
    } do
      export = exported(c)

      conn =
        build_conn()
        |> put_req_header("accept-encoding", "gzip, deflate, br")
        |> get(~p"/collections/greek-papers/pages.jsonl")

      assert conn.status == 200
      assert conn.state == :file
      assert header(conn, "content-type") == "application/x-ndjson; charset=utf-8"
      assert header(conn, "content-encoding") == "gzip"
      assert header(conn, "vary") =~ "accept-encoding"
      assert header(conn, "accept-ranges") == "bytes"
      # its own ETag: a different representation from the decompressed one
      assert header(conn, "etag") == ~s("#{binary_part(export.gz.sha256, 0, 32)}")
      assert conn.resp_body == gz_bytes(export)
      assert byte_size(:zlib.gunzip(conn.resp_body)) == export.jsonl.bytes

      # q=0 refuses it
      refused =
        build_conn()
        |> put_req_header("accept-encoding", "gzip;q=0")
        |> get(~p"/collections/greek-papers/pages.jsonl")

      assert header(refused, "content-encoding") == nil
      assert refused.state == :chunked
    end

    test "gzipped variant", %{collection: c} do
      export = exported(c)
      conn = get(build_conn(), ~p"/collections/greek-papers/pages.jsonl.gz")
      assert conn.status == 200
      assert header(conn, "content-type") == "application/gzip"

      assert header(conn, "content-disposition") ==
               ~s(attachment; filename="greek-papers.jsonl.gz")

      assert header(conn, "etag") == ~s("#{binary_part(export.gz.sha256, 0, 32)}")
      assert conn.resp_body == gz_bytes(export)
      assert header(conn, "vary") == nil
    end

    test "conditional GET: ETag and Last-Modified give 304s", %{collection: c} do
      exported(c)
      path = ~p"/collections/greek-papers/pages.jsonl"
      conn = get(build_conn(), path)
      etag = header(conn, "etag")

      not_modified = build_conn() |> put_req_header("if-none-match", etag) |> get(path)
      assert not_modified.status == 304
      assert not_modified.resp_body == ""
      assert cors?(not_modified)

      assert build_conn()
             |> put_req_header("if-modified-since", header(conn, "last-modified"))
             |> get(path)
             |> Map.get(:status) == 304

      assert build_conn()
             |> put_req_header("if-none-match", ~s("stale"))
             |> get(path)
             |> Map.get(:status) == 200
    end

    test "a new export changes the ETag", %{id: id, collection: c} do
      exported(c)
      etag = build_conn() |> get(~p"/collections/greek-papers/pages.jsonl") |> header("etag")

      Repo.get_by!(Page, item_id: id, canvas_index: 1)
      |> Ecto.Changeset.change(text: "new text", updated_at: ~N[2030-01-01 00:00:00])
      |> Repo.update!()

      exported(c)

      conn =
        build_conn()
        |> put_req_header("if-none-match", etag)
        |> get(~p"/collections/greek-papers/pages.jsonl")

      assert conn.status == 200
      assert header(conn, "etag") != etag
    end

    test "byte ranges", %{collection: c} do
      export = exported(c)
      full = gz_bytes(export)
      size = byte_size(full)
      path = ~p"/collections/greek-papers/pages.jsonl.gz"
      etag = build_conn() |> get(path) |> header("etag")

      conn = build_conn() |> put_req_header("range", "bytes=0-9") |> get(path)
      assert conn.status == 206
      assert header(conn, "content-range") == "bytes 0-9/#{size}"
      assert conn.resp_body == binary_part(full, 0, 10)

      conn = build_conn() |> put_req_header("range", "bytes=-5") |> get(path)
      assert conn.status == 206
      assert conn.resp_body == binary_part(full, size - 5, 5)

      conn = build_conn() |> put_req_header("range", "bytes=10-") |> get(path)
      assert conn.resp_body == binary_part(full, 10, size - 10)

      conn = build_conn() |> put_req_header("range", "bytes=#{size}-") |> get(path)
      assert conn.status == 416
      assert header(conn, "content-range") == "bytes */#{size}"

      # resuming with If-Range: our ETag gives the range, a stale one the whole file
      conn =
        build_conn()
        |> put_req_header("range", "bytes=0-9")
        |> put_req_header("if-range", etag)
        |> get(path)

      assert conn.status == 206

      conn =
        build_conn()
        |> put_req_header("range", "bytes=0-9")
        |> put_req_header("if-range", ~s("old"))
        |> get(path)

      assert conn.status == 200
      assert conn.resp_body == full
    end

    test "a known collection with no items exports nothing" do
      c =
        Repo.insert!(%Collection{
          slug: "empty",
          title: "Empty",
          filter: "Empty",
          source_url: "https://digital-collections.princeton.edu/collections/empty"
        })

      exported(c)
      conn = get(build_conn(), ~p"/collections/empty/pages.jsonl")
      assert conn.status == 200 and conn.resp_body == ""
      assert header(conn, "x-records") == "0"
    end

    test "per-IP limit on concurrent downloads: 429 while full, freed when holders end",
         %{collection: c} do
      exported(c)
      with_limits(per_ip: 1, total: 10)
      path = ~p"/collections/greek-papers/pages.jsonl"

      holder = hold_slot("127.0.0.1")
      conn = get(build_conn(), path)
      assert conn.status == 429
      assert header(conn, "retry-after") == "10"
      assert json_response(conn, 429) == %{"error" => "too_many_downloads"}
      assert cors?(conn)

      # 304s don't need a slot
      etag =
        ~s("#{binary_part(CollectionExports.current(c.id) |> elem(1) |> then(& &1.jsonl.sha256), 0, 32)}")

      assert build_conn()
             |> put_req_header("if-none-match", etag)
             |> get(path)
             |> Map.get(:status) == 304

      stop_holder(holder)
      assert get(build_conn(), path).status == 200
      # and a finished download gives its slot back
      assert DownloadLimiter.usage() == %{total: 0, by_ip: %{}}
    end

    test "the client IP comes from the configured proxy header", %{collection: c} do
      exported(c)
      with_limits(per_ip: 1, total: 10)
      GlamScribe.TestEnv.put_env(:client_ip_header, "fly-client-ip")

      path = ~p"/collections/greek-papers/pages.jsonl"
      holder = hold_slot("203.0.113.9")

      busy = build_conn() |> put_req_header("fly-client-ip", "203.0.113.9") |> get(path)
      assert busy.status == 429

      other = build_conn() |> put_req_header("fly-client-ip", "198.51.100.7") |> get(path)
      assert other.status == 200

      stop_holder(holder)
    end

    test "a total limit across clients", %{collection: c} do
      exported(c)
      with_limits(per_ip: 5, total: 2)
      holders = [hold_slot("192.0.2.1"), hold_slot("192.0.2.2")]
      assert get(build_conn(), ~p"/collections/greek-papers/pages.jsonl").status == 429
      Enum.each(holders, &stop_holder/1)
    end

    test "no database connection is held while a download is sent", %{collection: c} do
      exported(c)
      # decompressed as it's sent
      SendProbe.get(@endpoint, ~p"/collections/greek-papers/pages.jsonl")
      assert_received {:send_probe, :chunk, %{checked_out: false, in_transaction: false}}

      SendProbe.get(@endpoint, ~p"/collections/greek-papers/pages.jsonl.gz")
      assert_received {:send_probe, :send_file, %{checked_out: false, in_transaction: false}}
    end
  end

  describe "bulk downloads from object storage" do
    setup %{id: id} do
      dir = Path.join(System.tmp_dir!(), "glam_scribe_s3dl_#{System.unique_integer([:positive])}")
      GlamScribe.TestEnv.put_env(:collection_exports_dir, dir)
      on_exit(fn -> File.rm_rf(dir) end)

      c = Repo.insert!(%Collection{slug: "letters", title: "Letters", filter: "Letters"})
      Repo.insert!(%CollectionItem{collection_id: c.id, item_id: id})

      %{collection: c, bucket: GlamScribe.S3Stub.start()}
    end

    defp stored(c) do
      {:ok, export} = CollectionExports.generate(c)
      export
    end

    defp location(conn) do
      uri = conn |> header("location") |> URI.parse()
      {"#{uri.scheme}://#{uri.host}#{uri.path}", URI.decode_query(uri.query)}
    end

    defp signed?(query),
      do:
        query["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256" and query["X-Amz-Expires"] == "600" and
          query["X-Amz-Signature"] =~ ~r/^[0-9a-f]{64}$/

    test "before the first export: 202, and nothing asked of the bucket", %{
      collection: c,
      bucket: bucket
    } do
      conn = get(build_conn(), ~p"/collections/letters/pages.jsonl.gz")
      assert json_response(conn, 202)["status"] == "generating"
      assert header(conn, "retry-after") == "30"
      assert_enqueued(worker: ExportCollection, args: %{collection_id: c.id})
      assert GlamScribe.S3Stub.requests(bucket) == []
    end

    test ".jsonl.gz redirects to a presigned URL that names the download", %{
      collection: c,
      bucket: bucket
    } do
      export = stored(c)
      conn = get(build_conn(), ~p"/collections/letters/pages.jsonl.gz")

      assert conn.status == 302
      {url, query} = location(conn)
      assert url == "https://storage.example/downloads/exports/" <> export.gz.key
      assert signed?(query)
      assert query["response-content-disposition"] == ~s(attachment; filename="letters.jsonl.gz")
      refute Map.has_key?(query, "response-content-encoding")

      # the URL expires: never cached; the validators belong to the file, not the redirect
      assert header(conn, "cache-control") == "no-store"
      assert header(conn, "etag") == nil
      assert header(conn, "content-disposition") == nil
      assert header(conn, "x-records") == "2"
      assert cors?(conn)

      # only the upload went to the bucket: presigning is local
      assert [%{method: "PUT"}] = GlamScribe.S3Stub.requests(bucket)
    end

    test ".jsonl to a client that takes gzip: the object passed through, gzip-encoded", %{
      collection: c,
      bucket: bucket,
      id: id
    } do
      # not a redirect: the bucket may not apply response-content-encoding
      export = stored(c)

      conn =
        build_conn()
        |> put_req_header("accept-encoding", "gzip, br")
        |> get(~p"/collections/letters/pages.jsonl")

      assert conn.status == 200
      assert conn.state == :chunked
      assert header(conn, "content-type") == "application/x-ndjson; charset=utf-8"
      assert header(conn, "content-encoding") == "gzip"
      assert header(conn, "content-disposition") == ~s(attachment; filename="letters.jsonl")
      assert header(conn, "vary") =~ "accept-encoding"
      assert header(conn, "etag") == ~s("#{binary_part(export.gz.sha256, 0, 32)}")
      assert header(conn, "accept-ranges") == "none"
      assert cors?(conn)
      assert byte_size(conn.resp_body) == export.gz.bytes

      records =
        conn.resp_body
        |> :zlib.gunzip()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      assert Enum.map(records, & &1["record_id"]) == ["#{id}/0", "#{id}/1"]
      assert [%{method: "PUT"}, %{method: "GET"}] = GlamScribe.S3Stub.requests(bucket)
      assert DownloadLimiter.usage() == %{total: 0, by_ip: %{}}
    end

    test "redirects take no download slot", %{collection: c} do
      stored(c)
      with_limits(per_ip: 1, total: 10)
      holder = hold_slot("127.0.0.1")
      assert get(build_conn(), ~p"/collections/letters/pages.jsonl.gz").status == 302

      # what the app streams itself still does
      assert get(build_conn(), ~p"/collections/letters/pages.jsonl").status == 429
      stop_holder(holder)
    end

    test ".jsonl to a client that doesn't take gzip: fetched and decompressed as it arrives", %{
      collection: c,
      bucket: bucket,
      id: id
    } do
      export = stored(c)
      conn = get(build_conn(), ~p"/collections/letters/pages.jsonl")

      assert conn.status == 200
      assert conn.state == :chunked
      assert header(conn, "content-type") == "application/x-ndjson; charset=utf-8"
      assert header(conn, "content-disposition") == ~s(attachment; filename="letters.jsonl")
      assert header(conn, "content-encoding") == nil
      assert header(conn, "etag") == ~s("#{binary_part(export.jsonl.sha256, 0, 32)}")
      assert header(conn, "cache-control") == "public, max-age=300"
      assert cors?(conn)
      assert byte_size(conn.resp_body) == export.jsonl.bytes

      records = conn.resp_body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      assert Enum.map(records, & &1["record_id"]) == ["#{id}/0", "#{id}/1"]

      assert [%{method: "PUT"}, get] = GlamScribe.S3Stub.requests(bucket)
      assert get.method == "GET"
      assert get.path == "/downloads/exports/" <> export.gz.key
      assert get.headers["authorization"] =~ "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/"

      # and gives its slot back
      assert DownloadLimiter.usage() == %{total: 0, by_ip: %{}}
    end

    test "conditional requests are answered here, before any redirect or fetch", %{
      collection: c,
      bucket: bucket
    } do
      export = stored(c)
      gz_etag = ~s("#{binary_part(export.gz.sha256, 0, 32)}")
      jsonl_etag = ~s("#{binary_part(export.jsonl.sha256, 0, 32)}")

      for {path, etag, encoding} <- [
            {~p"/collections/letters/pages.jsonl.gz", gz_etag, nil},
            {~p"/collections/letters/pages.jsonl", gz_etag, "gzip"},
            {~p"/collections/letters/pages.jsonl", jsonl_etag, nil}
          ] do
        conn =
          build_conn()
          |> put_req_header("if-none-match", etag)
          |> then(&if(encoding, do: put_req_header(&1, "accept-encoding", encoding), else: &1))
          |> get(path)

        assert conn.status == 304, path
        assert header(conn, "etag") == etag
        assert cors?(conn)
      end

      last_modified = GlamScribeWeb.Freshness.http_date(export.generated_at)

      assert build_conn()
             |> put_req_header("if-modified-since", last_modified)
             |> get(~p"/collections/letters/pages.jsonl.gz")
             |> Map.get(:status) == 304

      assert [%{method: "PUT"}] = GlamScribe.S3Stub.requests(bucket)
    end

    test "an object the bucket can't give is a 503, logged", %{collection: c} do
      stored(c)
      GlamScribe.HTTPStub.stub(&Plug.Conn.send_resp(&1, 500, "<Error/>"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = get(build_conn(), ~p"/collections/letters/pages.jsonl")
          assert json_response(conn, 503) == %{"error" => "download_unavailable"}
          assert header(conn, "retry-after") == "30"
          assert header(conn, "cache-control") == "no-store"
          assert header(conn, "etag") == nil
          assert cors?(conn)
        end)

      assert log =~ "reading export collection-"
    end

    test "an institution's download redirects the same way", %{id: id} do
      inst =
        Repo.insert!(%GlamScribe.Library.Institution{
          domain: "example.edu",
          name: "Example Library",
          status: "approved"
        })

      Repo.update_all(from(i in GlamScribe.Library.Item, where: i.id == ^id),
        set: [institution_id: inst.id]
      )

      {:ok, export} = CollectionExports.generate(inst)
      conn = get(build_conn(), ~p"/institutions/example.edu/pages.jsonl.gz")
      assert conn.status == 302
      {url, query} = location(conn)
      assert url =~ export.gz.key

      assert query["response-content-disposition"] ==
               ~s(attachment; filename="example.edu.jsonl.gz")
    end
  end

  describe "no database connection is held while sending" do
    test "the probe sees a connection held inside a transaction (control)" do
      conn = SendProbe.attach(build_conn()) |> Plug.Conn.send_chunked(200)
      {:ok, _} = Repo.transaction(fn -> Plug.Conn.chunk(conn, "x") end)
      assert_received {:send_probe, :chunk, %{in_transaction: true, checked_out: true}}

      Plug.Conn.chunk(conn, "y")
      assert_received {:send_probe, :chunk, %{in_transaction: false, checked_out: false}}
    end

    test "per-item downloads query, release the connection, then send", %{id: id} do
      for path <- [
            ~p"/items/#{id}/pages.jsonl",
            ~p"/items/#{id}/text.txt",
            ~p"/items/#{id}/annotations.json",
            ~p"/iiif/items/#{id}/canvas/0/annotations.json"
          ] do
        conn = SendProbe.get(@endpoint, path)
        assert conn.status == 200, path
        assert_received {:send_probe, :send_resp, %{checked_out: false, in_transaction: false}}
      end
    end
  end

  test "CORS preflight", %{id: id} do
    for path <- [
          ~p"/items/#{id}/pages.jsonl",
          ~p"/collections/c/pages.jsonl",
          ~p"/iiif/items/#{id}/manifest.json"
        ] do
      conn = options(build_conn(), path)
      assert conn.status == 204
      assert cors?(conn)
      assert header(conn, "access-control-allow-headers") =~ "if-none-match"
    end
  end

  test "the published schema is served with CORS" do
    conn = get(build_conn(), "/schema/glam_scribe.page.v2.json")
    assert conn.status == 200
    assert cors?(conn)
    assert Jason.decode!(conn.resp_body)["title"] == "glam_scribe.page/2"
  end

  test "data endpoints don't carry the volunteer page's isolation headers", %{id: id} do
    conn = get(build_conn(), ~p"/items/#{id}/pages.jsonl")
    assert get_resp_header(conn, "cross-origin-embedder-policy") == []
    assert get_resp_header(conn, "cross-origin-opener-policy") == []
  end
end
