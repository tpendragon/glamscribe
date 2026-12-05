defmodule GlamScribe.ManifestRequestsCollectionsTest do
  @moduledoc """
  Requests for a IIIF Collection: each member is requested on its own
  (`GlamScribe.ManifestRequests`), and a manifest still becomes an item.
  """
  use GlamScribe.DataCase, async: true
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import ExUnit.CaptureLog

  alias GlamScribe.{HTTPStub, Institutions, ManifestRequests, Repo}
  alias GlamScribe.Library.{Item, ManifestRequest}
  alias GlamScribe.Workers.IngestRequest

  @site "https://cdm.yale.edu/iiif"
  @collection "#{@site}/2/yearbooks/manifest.json"

  setup do
    ip = "198.51.100.#{System.unique_integer([:positive])}"
    {:ok, req} = ManifestRequests.create(%{"url" => @collection}, ip: ip)
    {:ok, inst} = Institutions.approve(req.institution, "admin")
    %{req: req, inst: inst}
  end

  defp manifest(url, label) do
    "test/support/fixtures/manifest_v3.json"
    |> File.read!()
    |> Jason.decode!()
    |> Map.merge(%{"id" => url, "label" => %{"en" => [label]}})
  end

  defp v2_collection(label, manifests, collections \\ []) do
    %{
      "@type" => "sc:Collection",
      "label" => label,
      "manifests" => Enum.map(manifests, &%{"@type" => "sc:Manifest", "@id" => &1}),
      "collections" => Enum.map(collections, &%{"@type" => "sc:Collection", "@id" => &1})
    }
  end

  # (requests over http are made over https: the stub sees https)
  defp serve(routes) do
    HTTPStub.stub(fn conn ->
      case Map.get(routes, "https://#{conn.host}#{conn.request_path}") do
        nil -> Plug.Conn.send_resp(conn, 404, "")
        json -> Req.Test.json(conn, json)
      end
    end)
  end

  defp children(req),
    do: Repo.all(from r in ManifestRequest, where: r.parent_id == ^req.id, order_by: r.id)

  test "each member is requested on its own, and read like any request", %{req: req, inst: inst} do
    one = "http://cdm.yale.edu/iiif/yearbooks:1/manifest.json"
    one_https = "https://cdm.yale.edu/iiif/yearbooks:1/manifest.json"
    known = "#{@site}/yearbooks:2/manifest.json"
    waiting = "#{@site}/yearbooks:3/manifest.json"
    elsewhere = "https://library.elsewhere.edu/m/manifest"
    refused = "https://refused.edu/m/manifest"
    sub = "#{@site}/2/yearbooks-medical/manifest.json"

    Repo.insert!(%Item{id: "known", manifest_url: known})
    {:ok, already} = ManifestRequests.create(%{"url" => waiting}, ip: "203.0.113.9")
    Institutions.reject(Institutions.ensure_requested("refused.edu"), "admin")

    serve(%{
      @collection =>
        v2_collection(
          "SLU Yearbooks",
          [one, one, known, waiting, elsewhere, refused, "ftp://cdm.yale.edu/x"],
          [sub]
        ),
      one_https => manifest(one_https, "Yearbook 1944"),
      sub => v2_collection("Medical", [])
    })

    capture_log(fn -> assert :ok = perform_job(IngestRequest, %{request_id: req.id}) end)

    assert %{status: "collection", label: "SLU Yearbooks", item_id: nil} = Repo.reload(req)

    # the duplicate, the link already waiting, the rejected domain's and the
    # link that isn't https aren't requested again
    assert [a, b, c, d] = children(req)
    assert {a.url, a.status} == {one_https, "pending"}
    assert {b.url, b.status, b.item_id} == {known, "queued", "known"}
    assert {c.url, c.status} == {elsewhere, "pending"}
    assert {d.url, d.status} == {sub, "pending"}
    assert Enum.all?([a, b, c, d], &(&1.ip_hash == req.ip_hash and &1.public_id))
    assert c.institution_id != inst.id
    assert Repo.reload(already).parent_id == nil

    # the approved domain's members are fetched, spaced out; the new
    # domain's wait for its approval
    assert_enqueued(worker: IngestRequest, args: %{request_id: a.id})
    assert_enqueued(worker: IngestRequest, args: %{request_id: d.id})
    refute_enqueued(worker: IngestRequest, args: %{request_id: c.id})

    # a member: an item labelled with the collection's title
    assert :ok = perform_job(IngestRequest, %{request_id: a.id})
    a = ManifestRequests.get(a.id)
    assert a.status == "queued"
    assert a.item.label == "SLU Yearbooks — Yearbook 1944"

    # a collection inside it: a collection request of its own (an empty one
    # isn't a manifest)
    capture_log(fn -> assert :ok = perform_job(IngestRequest, %{request_id: d.id}) end)
    assert %{status: "failed"} = Repo.reload(d)

    # what the requester and the admins see
    assert ManifestRequests.child_counts([req.id]) == %{
             req.id => %{"queued" => 2, "pending" => 1, "failed" => 1}
           }

    assert [_, _, _, _] = ManifestRequests.list_children(req)
    assert [_] = ManifestRequests.list_children(req, 1)
    listed = ManifestRequests.list_recent() |> Enum.map(& &1.id)
    assert req.id in listed and already.id in listed
    refute a.id in listed

    # an admin tries the failed members again
    assert {:ok, 1} = ManifestRequests.retry_failed_children(req)
    assert %{status: "pending", error: nil} = Repo.reload(d)
    assert_enqueued(worker: IngestRequest, args: %{request_id: d.id})
    assert {:ok, 0} = ManifestRequests.retry_failed_children(req)
  end

  test "a v3 collection, and a member that's an item already under another link",
       %{req: req} do
    m = "#{@site}/v3/1/manifest"

    serve(%{
      @collection => %{
        "type" => "Collection",
        "label" => %{"en" => ["Maps"]},
        "items" => [%{"type" => "Manifest", "id" => m}]
      },
      m => manifest("https://cdm.yale.edu/other-id", "A map")
    })

    capture_log(fn -> assert :ok = perform_job(IngestRequest, %{request_id: req.id}) end)
    assert [child] = children(req)

    # the same manifest's item, ingested before under its own id
    existing =
      Repo.insert!(%Item{
        id: GlamScribe.IIIF.item_id("https://cdm.yale.edu/other-id"),
        manifest_url: "https://cdm.yale.edu/other-id"
      })

    assert :ok = perform_job(IngestRequest, %{request_id: child.id})
    assert %{status: "queued", item_id: id} = Repo.reload(child)
    assert id == existing.id
  end

  test "too many members, or nested too deep, fails in plain words", %{req: req} do
    serve(%{@collection => v2_collection("Big", ["#{@site}/1", "#{@site}/2"])})

    capture_log(fn ->
      assert {:ok, %{status: "failed", error: error}} =
               ManifestRequests.ingest(req, max_members: 1)

      assert error =~ "lists 2 items, more than we take at once (1)"
    end)

    # a collection three levels down
    parent =
      Enum.reduce(1..3, nil, fn _, parent ->
        Repo.insert!(%ManifestRequest{
          public_id: "p#{System.unique_integer([:positive])}",
          url: "#{@site}/level",
          institution_id: req.institution_id,
          status: "collection",
          parent_id: parent && parent.id
        })
      end)

    Repo.update_all(from(r in ManifestRequest, where: r.id == ^req.id),
      set: [status: "pending", error: nil, parent_id: parent.id]
    )

    capture_log(fn ->
      assert {:ok, %{status: "failed", error: error}} = ManifestRequests.ingest(Repo.reload(req))
      assert error =~ "too many levels deep"
    end)

    assert ManifestRequests.max_collection_members() == 10_000
  end
end
