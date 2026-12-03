defmodule GlamScribe.ManifestRequestsTest do
  use GlamScribe.DataCase, async: true
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import ExUnit.CaptureLog

  alias GlamScribe.{HTTPStub, Institutions, Library, ManifestRequests, Repo}
  alias GlamScribe.Library.{Item, ManifestRequest, Page}
  alias GlamScribe.Workers.IngestRequest

  doctest GlamScribe.ManifestRequests

  @yale "https://collections.library.yale.edu/manifests/2002826"

  # every test has its own client address, so the per-IP limit (global ETS)
  # doesn't leak between async tests
  setup do
    %{ip: "198.51.100.#{System.unique_integer([:positive])}"}
  end

  # a v3 manifest whose id is `url`; every request the app makes is sent to
  # the test process as {:http, url}
  defp manifest(url) do
    "test/support/fixtures/manifest_v3.json"
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("id", url)
  end

  defp serve(routes) do
    test = self()

    HTTPStub.stub(fn conn ->
      url = "https://#{conn.host}#{conn.request_path}"
      send(test, {:http, url})

      case Map.get(routes, url) do
        {:redirect, to} ->
          conn |> Plug.Conn.put_resp_header("location", to) |> Plug.Conn.send_resp(302, "")

        {:status, s} ->
          Plug.Conn.send_resp(conn, s, "nope")

        {:body, body} ->
          Plug.Conn.send_resp(conn, 200, body)

        %{} = json ->
          Req.Test.json(conn, json)

        nil ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp create(attrs, ip), do: ManifestRequests.create(attrs, ip: ip)

  describe "create/2" do
    test "a new .edu domain: pending, nothing fetched, nothing enqueued", %{ip: ip} do
      serve(%{})

      assert {:ok, req} =
               create(
                 %{"url" => " #{@yale}#frag ", "note" => " a diary ", "email" => "me@x.org"},
                 ip
               )

      assert %ManifestRequest{status: "pending", url: @yale, note: "a diary", email: "me@x.org"} =
               req

      assert req.institution.domain == "yale.edu"
      assert req.institution.status == "pending"
      assert byte_size(req.public_id) >= 16
      # the address is only kept as an HMAC
      assert req.ip_hash == ManifestRequests.ip_hash(ip)
      refute req.ip_hash =~ ip

      refute_received {:http, _}
      refute_enqueued(worker: IngestRequest)
    end

    test "any library's website, not only a .edu one, waits for approval the same way",
         %{ip: ip} do
      serve(%{})
      url = "https://iiif.bodleian.ox.ac.uk/iiif/manifest/x.json"
      assert {:ok, req} = create(%{"url" => url}, ip)
      assert %ManifestRequest{status: "pending", url: ^url} = req
      assert req.institution.domain == "iiif.bodleian.ox.ac.uk"
      assert req.institution.status == "pending"
      refute_received {:http, _}
      refute_enqueued(worker: IngestRequest)
    end

    test "invalid input is a changeset error on the url (or email)", %{ip: ip} do
      assert {:error, cs} = create(%{"url" => ""}, ip)
      assert %{url: ["Enter the link to the item."]} = errors_on(cs)

      assert {:error, cs} = create(%{"url" => "https://localhost/manifest"}, ip)
      assert %{url: [msg]} = errors_on(cs)
      assert msg =~ "public website"
      assert cs.action == :insert

      assert {:error, cs} = create(%{"url" => @yale, "email" => "not an email"}, ip)
      assert %{email: [_]} = errors_on(cs)

      assert Repo.aggregate(ManifestRequest, :count) == 0
    end

    test "an approved domain is enqueued at once", %{ip: ip} do
      url = "https://figgy.princeton.edu/concern/scanned_resources/x/manifest"
      assert {:ok, req} = create(%{"url" => url}, ip)
      assert req.status == "pending"
      assert_enqueued(worker: IngestRequest, args: %{request_id: req.id})
    end

    test "asking again for a waiting URL returns the same request", %{ip: ip} do
      {:ok, a} = create(%{"url" => @yale}, ip)
      {:ok, b} = create(%{"url" => @yale <> "#again"}, ip)
      assert a.id == b.id
      assert Repo.aggregate(ManifestRequest, :count) == 1
    end

    test "a URL whose item exists is queued and linked without fetching", %{ip: ip} do
      serve(%{})
      Repo.insert!(%Item{id: "existing", manifest_url: @yale, label: "Diary"})

      assert {:ok, %{status: "queued", item_id: "existing"}} = create(%{"url" => @yale}, ip)
      refute_received {:http, _}
      refute_enqueued(worker: IngestRequest)
    end

    test "a rejected domain is refused", %{ip: ip} do
      {:ok, _} = Institutions.reject(Institutions.ensure_requested("yale.edu"), "admin")
      assert {:error, cs} = create(%{"url" => @yale}, ip)
      assert %{url: [msg]} = errors_on(cs)
      assert msg =~ "yale.edu"
    end

    test "per-address limit: only kept requests count", %{ip: ip} do
      limit = ManifestRequests.per_ip_per_hour()

      # invalid ones don't count
      for _ <- 1..3, do: {:error, _} = create(%{"url" => "nope"}, ip)

      for n <- 1..limit, do: {:ok, _} = create(%{"url" => "#{@yale}/#{n}"}, ip)

      assert {:error, {:rate_limited, secs}} = create(%{"url" => "#{@yale}/x"}, ip)
      assert secs > 0
      # another address isn't affected
      assert {:ok, _} = create(%{"url" => "#{@yale}/x"}, ip <> "0")
      # and the window passes
      later = GlamScribe.RateLimiter.now_ms() + 3_600_000
      assert {:ok, _} = ManifestRequests.create(%{"url" => "#{@yale}/y"}, ip: ip, now: later)
    end

    test "without a known address the requests share one bucket" do
      assert {:ok, req} =
               ManifestRequests.create(%{"url" => "#{@yale}/anon-#{System.unique_integer()}"})

      assert req.ip_hash == ManifestRequests.ip_hash("unknown")
    end
  end

  describe "reject/2" do
    test "rejects pending requests only", %{ip: ip} do
      {:ok, req} = create(%{"url" => @yale}, ip)
      assert {:ok, %{status: "rejected", decided_by: "a@x"}} = ManifestRequests.reject(req, "a@x")
      req = Repo.reload(req)
      assert ManifestRequests.reject(req, "a@x") == {:error, {:not_pending, "rejected"}}
    end
  end

  describe "ingest (approval and the job)" do
    setup %{ip: ip} do
      {:ok, req} = create(%{"url" => @yale}, ip)
      %{req: req, inst: req.institution}
    end

    test "approval enqueues; the job fetches and creates the item", %{req: req, inst: inst} do
      serve(%{@yale => manifest(@yale)})
      refute_received {:http, _}

      {:ok, _} = Institutions.approve(inst, "admin@example.com")
      assert_enqueued(worker: IngestRequest, args: %{request_id: req.id})

      assert :ok = perform_job(IngestRequest, %{request_id: req.id})
      assert_received {:http, @yale}

      req = ManifestRequests.get(req.id)
      assert req.status == "queued"
      assert %Item{label: "Book One", institution_id: inst_id} = req.item
      assert inst_id == inst.id
      # its pages are offered to volunteers
      assert Repo.aggregate(
               from(p in Page, where: p.item_id == ^req.item_id and p.status == "offered"),
               :count
             ) > 0

      assert ManifestRequests.list_recent() |> Enum.map(& &1.id) == [req.id]

      # done is done: running again changes nothing and fetches nothing
      assert :ok = perform_job(IngestRequest, %{request_id: req.id})
      refute_received {:http, _}
    end

    test "nothing is fetched while the domain isn't approved", %{req: req, inst: inst} do
      serve(%{@yale => manifest(@yale)})

      assert {:cancel, :institution_not_approved} =
               perform_job(IngestRequest, %{request_id: req.id})

      # rejecting the domain rejects the request: the job has nothing to do
      {:ok, _} = Institutions.reject(inst, "admin")
      assert :ok = perform_job(IngestRequest, %{request_id: req.id})
      assert Repo.reload(req).status == "rejected"
      refute_received {:http, _}
      assert {:cancel, :request_not_found} = perform_job(IngestRequest, %{request_id: -1})
    end

    test "an existing item is linked, not re-offered", %{req: req, inst: inst} do
      {:ok, _} = Institutions.approve(inst, "admin")
      m = manifest(@yale <> "/other-id")
      serve(%{@yale => m})

      # the same manifest was ingested earlier under its own id URL
      {:ok, parsed} = GlamScribe.IIIF.fetch_manifest(@yale)
      {:ok, item} = Library.ingest_manifest(parsed, enqueue: false)

      Repo.update_all(from(i in Item, where: i.id == ^item.id),
        set: [manifest_url: "https://elsewhere.yale.edu/m"]
      )

      assert :ok = perform_job(IngestRequest, %{request_id: req.id})
      req = Repo.reload(req)
      assert req.status == "queued"
      assert req.item_id == item.id
      # pages untouched (never offered)
      refute Repo.exists?(from p in Page, where: p.item_id == ^item.id and p.status == "offered")
    end

    test "an item that appeared meanwhile is linked without fetching", %{req: req, inst: inst} do
      {:ok, _} = Institutions.approve(inst, "admin")
      serve(%{})
      Repo.insert!(%Item{id: "meanwhile", manifest_url: @yale})
      assert :ok = perform_job(IngestRequest, %{request_id: req.id})
      assert %{status: "queued", item_id: "meanwhile"} = Repo.reload(req)
      refute_received {:http, _}
    end

    test "redirects are followed within the domain only", %{req: req, inst: inst} do
      {:ok, _} = Institutions.approve(inst, "admin")
      final = "https://iiif.yale.edu/final/manifest"

      serve(%{
        @yale => {:redirect, "https://iiif.yale.edu/hop"},
        "https://iiif.yale.edu/hop" => {:redirect, "/final/manifest"},
        final => manifest(final)
      })

      assert :ok = perform_job(IngestRequest, %{request_id: req.id})
      assert %{status: "queued"} = Repo.reload(req)
      assert_received {:http, ^final}
    end

    test "failures are recorded in plain language", %{req: req, inst: inst} do
      {:ok, _} = Institutions.approve(inst, "admin")

      cases = [
        {%{@yale => {:redirect, "https://evil.example.com/m"}}, "away from"},
        {%{@yale => {:redirect, "http://internal.yale.edu/m"}}, "away from"},
        {%{@yale => {:status, 404}}, "not found"},
        {%{@yale => {:status, 500}}, "HTTP 500"},
        {%{@yale => {:status, 302}}, "HTTP 302"},
        {%{@yale => {:body, "<html>"}}, "IIIF manifest"},
        {%{@yale => %{"something" => "else"}}, "IIIF manifest"},
        # manifest-shaped but unreadable
        {%{@yale => %{"sequences" => [1]}}, "IIIF manifest"},
        {%{@yale => %{"manifests" => [%{"@id" => "https://yale.edu/v1"}]}}, "several volumes"},
        {%{@yale => {:redirect, @yale}}, "too many"}
      ]

      for {routes, msg} <- cases do
        Repo.update_all(from(r in ManifestRequest, where: r.id == ^req.id),
          set: [status: "pending"]
        )

        serve(routes)

        # (on the job's last attempt: a busy library is otherwise tried again)
        capture_log(fn ->
          assert :ok = perform_job(IngestRequest, %{request_id: req.id}, attempt: 6)
        end)

        req = Repo.reload(req)
        assert req.status == "failed", inspect(routes)
        assert req.error =~ msg, "#{inspect(routes)}: #{req.error}"
      end
    end

    test "a host that resolves to our own network (or nowhere) is never fetched",
         %{req: req, inst: inst} do
      {:ok, _} = Institutions.approve(inst, "admin")
      serve(%{@yale => manifest(@yale)})

      for {addresses, why} <- [
            {{:ok, [{10, 1, 2, 3}]}, "private"},
            {{:ok, [{128, 36, 0, 1}, {0xFDAA, 0, 0, 0, 0, 0, 0, 2}]},
             "one of them on Fly's network"},
            {{:ok, [{127, 0, 0, 1}]}, "loopback"},
            {{:error, :nxdomain}, "nowhere"}
          ] do
        Repo.update_all(from(r in ManifestRequest, where: r.id == ^req.id),
          set: [status: "pending", error: nil]
        )

        assert {:ok, failed} =
                 ManifestRequests.ingest(Repo.reload(req), resolve: fn _ -> addresses end)

        assert failed.status == "failed", why
        assert failed.error =~ "isn't a website on the public internet", why
        refute_received {:http, _}
      end
    end

    test "a redirect to a name on the same site that resolves privately isn't followed",
         %{req: req, inst: inst} do
      {:ok, _} = Institutions.approve(inst, "admin")
      inner = "https://intranet.yale.edu/manifest"
      serve(%{@yale => {:redirect, inner}, inner => manifest(inner)})

      resolve = fn
        "intranet.yale.edu" -> {:ok, [{192, 168, 1, 5}]}
        _ -> {:ok, [{128, 36, 0, 1}]}
      end

      assert {:ok, %{status: "failed", error: error}} =
               ManifestRequests.ingest(req, resolve: resolve)

      assert error =~ "intranet.yale.edu isn't a website on the public internet"
      assert_received {:http, @yale}
      refute_received {:http, ^inner}
    end

    test "a busy library is asked again later, and only fails after the last try",
         %{req: req, inst: inst} do
      {:ok, _} = Institutions.approve(inst, "admin")

      for status <- [403, 429, 503] do
        Repo.update_all(from(r in ManifestRequest, where: r.id == ^req.id),
          set: [status: "pending", error: nil]
        )

        serve(%{@yale => {:status, status}})

        capture_log(fn ->
          assert {:error, {:busy, {:http, ^status}}} =
                   perform_job(IngestRequest, %{request_id: req.id}, attempt: 1)
        end)

        # still pending, saying why and that we'll try again
        assert %{status: "pending", error: error} = Repo.reload(req)
        assert error =~ "HTTP #{status}" and error =~ "try again"
      end

      # the next try finds it
      serve(%{@yale => manifest(@yale)})
      assert :ok = perform_job(IngestRequest, %{request_id: req.id}, attempt: 2)
      assert %{status: "queued"} = Repo.reload(req)

      # 5, 10, 20, 40, 80 minutes
      assert for(a <- 1..5, do: IngestRequest.backoff(%Oban.Job{attempt: a})) ==
               [300, 600, 1200, 2400, 4800]
    end

    test "busy?/1: refusals, server errors and timeouts" do
      assert ManifestRequests.busy?({:http, 503})
      assert ManifestRequests.busy?(:timeout)
      assert ManifestRequests.busy?(%Req.TransportError{reason: :econnrefused})
      refute ManifestRequests.busy?(:not_a_manifest)
    end

    test "only a failed request can be retried", %{req: req} do
      assert ManifestRequests.retry(req) == {:error, {:not_failed, "pending"}}
    end

    test "describe/1 covers the remaining reasons" do
      assert ManifestRequests.describe(:too_large) =~ "too large"
      assert ManifestRequests.describe(:timeout) =~ "too long"
      assert ManifestRequests.describe(:whatever) =~ "couldn't read"
    end
  end

  describe "admin ingest approves its domain" do
    test "Library.ingest/2 from a pending domain approves it and enqueues its requests", %{ip: ip} do
      {:ok, waiting} = create(%{"url" => @yale <> "/waiting"}, ip)
      url = "https://iiif.yale.edu/admin/manifest"
      serve(%{url => manifest(url)})

      assert {:ok, item} = Library.ingest(url)
      inst = Institutions.get_by_domain("yale.edu")
      assert inst.status == "approved"
      assert inst.approved_by == "admin ingest"
      assert item.institution_id == inst.id
      assert_enqueued(worker: IngestRequest, args: %{request_id: waiting.id})
    end
  end
end
