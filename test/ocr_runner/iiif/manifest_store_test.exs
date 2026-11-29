defmodule OcrRunner.IIIF.ManifestStoreTest do
  # the global Req stub and the store's shared state: not async
  use OcrRunner.DataCase, async: false
  use OcrRunner.HTTPStub
  use Oban.Testing, repo: OcrRunner.Repo

  @moduletag :capture_log

  import OcrRunner.DatasetFixtures

  alias OcrRunner.{HTTPStub, IIIF, Library}
  alias OcrRunner.IIIF.{ItemManifest, ManifestStore}
  alias OcrRunner.Workers.RefreshManifest

  @body File.read!(Path.expand("../../support/fixtures/figgy_v2_manifest.json", __DIR__))

  setup do
    ManifestStore.clear_failures()
    {:ok, requests} = Agent.start_link(fn -> [] end)
    %{requests: requests}
  end

  defp requests(agent), do: agent |> Agent.get(& &1) |> Enum.reverse()

  # serve the fixture manifest (ETag "v1"), recording each request's headers
  defp serve_fixture(agent, etag \\ ~s("v1"), body \\ @body) do
    HTTPStub.stub(fn conn ->
      Agent.update(agent, &[{conn.request_path, conn.req_headers} | &1])

      conn
      |> Plug.Conn.put_resp_header("etag", etag)
      |> Plug.Conn.put_resp_header("last-modified", "Sat, 28 Nov 2026 09:05:03 GMT")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, body)
    end)
  end

  defp put_env(key, value) do
    prev = Application.get_env(:ocr_runner, key)
    Application.put_env(:ocr_runner, key, value)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ocr_runner, key, prev),
        else: Application.delete_env(:ocr_runner, key)
    end)
  end

  describe "ingest" do
    test "stores the fetched source manifest with its validators", %{requests: r} do
      serve_fixture(r)
      assert {:ok, item} = Library.ingest(v2_url(), enqueue: false)

      assert %ItemManifest{} = m = ManifestStore.get(item.id)
      assert m.source_url == v2_url()
      assert m.etag == ~s("v1")
      assert m.last_modified == "Sat, 28 Nov 2026 09:05:03 GMT"
      assert m.byte_size == byte_size(@body)
      assert m.sha256 == :crypto.hash(:sha256, @body) |> Base.encode16(case: :lower)
      assert byte_size(m.body_gz) < byte_size(@body)
      assert ManifestStore.decode(m) == Jason.decode!(@body)
      assert ManifestStore.version(item.id) == m.sha256
      assert length(requests(r)) == 1

      # reading it back costs no request
      assert {:ok, json} = ManifestStore.source_json(item)
      assert json == Jason.decode!(@body)
      assert length(requests(r)) == 1

      # re-ingesting replaces it
      serve_fixture(r, ~s("v2"), String.replace(@body, "Kathimerini", "Kathimerini!"))
      assert {:ok, _} = Library.ingest(v2_url(), enqueue: false)
      assert ManifestStore.get(item.id).etag == ~s("v2")
      assert ManifestStore.version(item.id) != m.sha256
    end
  end

  describe "items without a stored manifest" do
    setup do
      %{item: insert_item()}
    end

    test "fetched once on first use, then read from the database", %{item: item, requests: r} do
      serve_fixture(r)
      assert ManifestStore.version(item.id) == nil

      assert {:ok, json} = ManifestStore.source_json(item)
      assert json["label"]
      assert {:ok, ^json} = ManifestStore.source_json(item)
      assert length(requests(r)) == 1
      assert ManifestStore.get(item.id).source_url == v2_url()
    end

    test "single-flight: concurrent first uses share one fetch", %{item: item, requests: r} do
      test = self()

      HTTPStub.stub(fn conn ->
        Agent.update(r, &[{conn.request_path, conn.req_headers} | &1])
        send(test, {:fetching, self()})

        receive do
          :go -> Req.Test.json(conn, Jason.decode!(@body))
        end
      end)

      tasks = for _ <- 1..5, do: Task.async(fn -> ManifestStore.source_json(item) end)
      assert_receive {:fetching, fetcher}, 2_000

      # wait until the four others are queued behind the fetch in progress
      wait_until(fn ->
        case :sys.get_state(ManifestStore).inflight do
          %{} = inflight when map_size(inflight) == 1 ->
            [flight] = Map.values(inflight)
            length(flight.waiters) == 4

          _ ->
            false
        end
      end)

      send(fetcher, :go)
      results = Task.await_many(tasks)

      assert Enum.uniq(results) == [{:ok, Jason.decode!(@body)}]
      assert length(requests(r)) == 1
      refute_received {:fetching, _}
      assert :sys.get_state(ManifestStore).inflight == %{}
    end

    test "failures are remembered briefly: no request while remembered", %{
      item: item,
      requests: r
    } do
      HTTPStub.stub(fn conn ->
        Agent.update(r, &[{conn.request_path, conn.req_headers} | &1])
        Plug.Conn.send_resp(conn, 503, "busy")
      end)

      assert {:error, {:http, 503}} = ManifestStore.source_json(item)
      assert {:error, {:http, 503}} = ManifestStore.source_json(item)
      assert length(requests(r)) == 1
      assert ManifestStore.get(item.id) == nil

      # expired (ttl 0): tried again
      put_env(:manifest_negative_ttl_ms, 0)
      assert {:error, {:http, 503}} = ManifestStore.source_json(item)
      assert length(requests(r)) == 2
    end

    test "waiters share a failure too", %{item: item} do
      test = self()

      HTTPStub.stub(fn conn ->
        send(test, {:fetching, self()})

        receive do
          :go -> Plug.Conn.send_resp(conn, 500, "")
        end
      end)

      tasks = for _ <- 1..2, do: Task.async(fn -> ManifestStore.source_json(item) end)
      assert_receive {:fetching, fetcher}, 2_000

      wait_until(fn ->
        match?([%{waiters: [_]}], Map.values(:sys.get_state(ManifestStore).inflight))
      end)

      send(fetcher, :go)
      assert Task.await_many(tasks) == [{:error, {:http, 500}}, {:error, {:http, 500}}]
    end

    test "a fetch whose process dies releases its waiters", %{item: item} do
      test = self()

      HTTPStub.stub(fn _conn ->
        send(test, {:fetching, self()})
        receive do: (:never -> :ok)
      end)

      leader = Task.async(fn -> ManifestStore.source_json(item) end)
      assert_receive {:fetching, _}, 2_000
      waiter = Task.async(fn -> ManifestStore.source_json(item) end)

      wait_until(fn ->
        match?([%{waiters: [_]}], Map.values(:sys.get_state(ManifestStore).inflight))
      end)

      Task.shutdown(leader, :brutal_kill)
      assert Task.await(waiter) == {:error, :fetch_aborted}
      assert :sys.get_state(ManifestStore).inflight == %{}
    end

    test "a crash while fetching is an error, not a crash of the caller", %{item: item} do
      HTTPStub.stub(fn conn -> Req.Test.json(conn, %{"not" => "a manifest"}) end)
      # a JSON object that isn't a manifest is stored as fetched; a bad item
      # id makes the database write fail inside the fetch
      bad = %{item | id: "no-such-item"}
      assert {:error, {:error, %Ecto.ConstraintError{}}} = ManifestStore.source_json(bad)
    end

    test "a fetch that lands while we wait to claim is used, not repeated", %{item: item} do
      HTTPStub.stub(fn conn -> flunk("unexpected request #{conn.request_path}") end)
      :ok = :sys.suspend(ManifestStore)
      # finds nothing stored, then waits to claim the URL
      task = Task.async(fn -> ManifestStore.source_json(item) end)

      wait_until(fn ->
        match?({:messages, [_ | _]}, Process.info(Process.whereis(ManifestStore), :messages))
      end)

      # meanwhile another fetch (e.g. on another node) stored it
      {:ok, _} = ManifestStore.put(item.id, %{url: v2_url(), body: @body})
      :ok = :sys.resume(ManifestStore)
      assert {:ok, %{"label" => _}} = Task.await(task)
    end

    test "a result for a URL nobody is fetching is ignored" do
      assert GenServer.call(ManifestStore, {:done, "https://example.org/x", {:ok, %{}}}) == :ok
    end

    test "unrelated monitors going down are ignored" do
      send(ManifestStore, {:DOWN, make_ref(), :process, self(), :normal})
      assert :sys.get_state(ManifestStore).inflight == %{}
    end
  end

  describe "refresh (admin)" do
    setup do
      %{item: insert_item()}
    end

    test "a conditional GET with the stored validators; 304 keeps the copy", %{
      item: item,
      requests: r
    } do
      {:ok, stored} =
        ManifestStore.put(item.id, %{
          url: v2_url(),
          body: @body,
          etag: ~s("v1"),
          last_modified: "Sat, 28 Nov 2026 09:05:03 GMT"
        })

      HTTPStub.stub(fn conn ->
        Agent.update(r, &[{conn.request_path, conn.req_headers} | &1])
        Plug.Conn.send_resp(conn, 304, "")
      end)

      # fetched_at has second precision: make the touch visible
      ItemManifest
      |> Repo.update_all(set: [fetched_at: ~U[2020-01-01 00:00:00Z]])

      assert {:ok, :not_modified} = ManifestStore.refresh(item)
      [{_, headers}] = requests(r)
      assert {"if-none-match", ~s("v1")} in headers
      assert {"if-modified-since", "Sat, 28 Nov 2026 09:05:03 GMT"} in headers

      m = ManifestStore.get(item.id)
      assert m.sha256 == stored.sha256
      assert DateTime.compare(m.fetched_at, ~U[2020-01-01 00:00:00Z]) == :gt
    end

    test "a changed manifest replaces the stored one", %{item: item, requests: r} do
      ManifestStore.put(item.id, %{url: v2_url(), body: "{}", etag: ~s("v0")})
      serve_fixture(r, ~s("v2"))
      assert {:ok, :updated} = ManifestStore.refresh(item)
      assert ManifestStore.get(item.id).etag == ~s("v2")
      assert {:ok, %{"label" => _}} = ManifestStore.source_json(item)
    end

    test "with nothing stored it stores; a remembered failure is forgotten", %{
      item: item,
      requests: r
    } do
      HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 500, "") end)
      assert {:error, _} = ManifestStore.source_json(item)

      serve_fixture(r)
      assert {:ok, :stored} = ManifestStore.refresh(item)
      [{_, headers}] = requests(r)
      refute List.keymember?(headers, "if-none-match", 0)
      assert {:ok, _} = ManifestStore.source_json(item)
    end

    test "errors are returned", %{item: item} do
      HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
      assert {:error, {:http, 404}} = ManifestStore.refresh(item)
    end

    test "reprocessing an item enqueues a refresh; the job refreshes", %{item: item, requests: r} do
      Library.reprocess_item(item.id, "browser-glm")
      assert_enqueued(worker: RefreshManifest, args: %{item_id: item.id})

      serve_fixture(r)
      assert :ok = perform_job(RefreshManifest, %{item_id: item.id})
      assert ManifestStore.get(item.id)

      HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)
      assert {:cancel, :manifest_not_found} = perform_job(RefreshManifest, %{item_id: item.id})
      HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 500, "") end)
      assert {:error, {:http, 500}} = perform_job(RefreshManifest, %{item_id: item.id})
      assert {:cancel, :item_not_found} = perform_job(RefreshManifest, %{item_id: "nope"})
    end
  end

  describe "fetch_document/2" do
    test "a body over the size cap is abandoned as it streams" do
      HTTPStub.stub(fn conn ->
        conn = Plug.Conn.send_chunked(conn, 200)

        Enum.reduce_while(1..100, conn, fn _, conn ->
          case Plug.Conn.chunk(conn, String.duplicate("x", 400)) do
            {:ok, conn} -> {:cont, conn}
            _ -> {:halt, conn}
          end
        end)
      end)

      assert {:error, :too_large} = IIIF.fetch_document("https://example.org/m", max_bytes: 1000)

      put_env(:manifest_max_bytes, 10)
      HTTPStub.stub(fn conn -> Req.Test.json(conn, %{"a" => "long enough"}) end)
      assert {:error, :too_large} = IIIF.fetch_document("https://example.org/m")
    end

    test "conditional headers and 304" do
      test = self()

      HTTPStub.stub(fn conn ->
        send(test, {:headers, conn.req_headers})
        Plug.Conn.send_resp(conn, 304, "")
      end)

      assert :not_modified =
               IIIF.fetch_document("https://example.org/m", etag: ~s("e"), last_modified: "")

      assert_received {:headers, headers}
      assert {"if-none-match", ~s("e")} in headers
      refute List.keymember?(headers, "if-modified-since", 0)
    end

    test "non-manifest bodies and errors" do
      HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 200, "[1, 2]") end)
      assert {:error, :not_a_manifest} = IIIF.fetch_document("https://example.org/m")
      HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 200, "<html>") end)
      assert {:error, :not_a_manifest} = IIIF.fetch_document("https://example.org/m")
      HTTPStub.stub(fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      assert {:error, %Req.TransportError{}} = IIIF.fetch_document("https://example.org/m")
      HTTPStub.stub(fn _conn -> raise "boom" end)
      assert {:error, %RuntimeError{}} = IIIF.fetch_document("https://example.org/m")
    end

    test "the whole fetch has a deadline" do
      HTTPStub.stub(fn _conn -> receive do: (:never -> :ok) end)
      assert {:error, :timeout} = IIIF.fetch_document("https://example.org/m", deadline_ms: 50)
    end

    test "a 304 for a first fetch is an error" do
      item = insert_item()
      HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 304, "") end)
      assert {:error, :unexpected_not_modified} = ManifestStore.source_json(item)
    end
  end

  # poll a condition on another process's state (no sleeping)
  defp wait_until(fun, tries \\ 10_000) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> wait_until(fun, tries - 1)
    end
  end
end
