defmodule GlamScribe.CollectionsIiifTest do
  @moduledoc """
  A requested IIIF Collection is a collection in the library, as
  digital-collections.princeton.edu's are: its items join it as its members'
  requests are read in, and its progress follows theirs.
  """
  use GlamScribe.DataCase, async: true
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import ExUnit.CaptureLog

  alias GlamScribe.{Collections, HTTPStub, Institutions, Library, ManifestRequests, Repo}
  alias GlamScribe.Library.{Collection, CollectionItem, Item, ManifestRequest}
  alias GlamScribe.Workers.IngestRequest

  doctest GlamScribe.Collections, only: [iiif_slug: 2]

  @site "https://cdm.yale.edu/iiif"
  @collection "#{@site}/2/yearbooks/manifest.json"

  setup do
    {:ok, req} =
      ManifestRequests.create(%{"url" => @collection},
        ip: "198.51.100.#{System.unique_integer([:positive])}"
      )

    {:ok, _} = Institutions.approve(req.institution, "admin")
    %{req: req}
  end

  defp manifest(url, label) do
    "test/support/fixtures/manifest_v3.json"
    |> File.read!()
    |> Jason.decode!()
    |> Map.merge(%{"id" => url, "label" => %{"en" => [label]}})
  end

  defp collection(label, manifests, collections \\ []),
    do: %{
      "@type" => "sc:Collection",
      "label" => label,
      "manifests" => Enum.map(manifests, &%{"@id" => &1}),
      "collections" => Enum.map(collections, &%{"@id" => &1})
    }

  defp serve(routes) do
    HTTPStub.stub(fn conn ->
      case Map.get(routes, "https://#{conn.host}#{conn.request_path}") do
        nil -> Plug.Conn.send_resp(conn, 404, "")
        json -> Req.Test.json(conn, json)
      end
    end)
  end

  defp members(c),
    do:
      Repo.all(
        from ci in CollectionItem,
          where: ci.collection_id == ^c.id,
          select: ci.item_id,
          order_by: ci.item_id
      )

  defp expand(req),
    do: capture_log(fn -> assert :ok = perform_job(IngestRequest, %{request_id: req.id}) end)

  test "a requested collection gathers its items as they're read in", %{req: req} do
    one = "#{@site}/yearbooks:1/manifest.json"
    two = "#{@site}/yearbooks:2/manifest.json"
    known = "#{@site}/yearbooks:3/manifest.json"
    Repo.insert!(%Item{id: "known", manifest_url: known})

    serve(%{
      @collection => collection("SLU Yearbooks", [one, two, known]),
      one => manifest(one, "1944"),
      two => manifest(two, "1945")
    })

    expand(req)
    req = Repo.reload!(req) |> Repo.preload(:collection)

    assert %Collection{kind: "iiif", title: "SLU Yearbooks", source_url: @collection, filter: nil} =
             c = req.collection

    assert c.slug =~ ~r/^slu-yearbooks-[0-9a-f]{6}$/
    # the item already in the library is in it at once
    assert members(c) == ["known"]

    assert %{item_count: 3, ingested_count: 1, failed_count: 0, status: "running"} =
             Repo.reload!(c)

    [a, b] =
      Repo.all(
        from r in ManifestRequest,
          where: r.parent_id == ^req.id and r.status == "pending",
          order_by: r.id
      )

    assert :ok = perform_job(IngestRequest, %{request_id: a.id})
    a = Repo.reload!(a)
    assert a.item_id in members(c)

    # the last one fails: the collection is done, one short
    serve(%{})
    capture_log(fn -> assert :ok = perform_job(IngestRequest, %{request_id: b.id}) end)

    assert %{ingested_count: 2, failed_count: 1, status: "done", completed_at: %DateTime{}} =
             Repo.reload!(c)

    # tried again: waiting, then in
    {:ok, _} = ManifestRequests.retry(Repo.reload!(b))
    assert %{status: "running", completed_at: nil} = Repo.reload!(c)
    serve(%{two => manifest(two, "1945")})
    assert :ok = perform_job(IngestRequest, %{request_id: b.id})
    assert %{ingested_count: 3, failed_count: 0, status: "done"} = Repo.reload!(c)
    assert length(members(c)) == 3

    # it's one of the library's collections, with its items counted
    assert %{items: 3} = Enum.find(Library.list_collections(), &(&1.id == c.id))

    # asked for again: the same collection
    serve(%{@collection => collection("SLU Yearbooks", [one, two, known])})
    {:ok, again} = ManifestRequests.create(%{"url" => @collection}, ip: "203.0.113.77")
    expand(again)
    assert Repo.reload!(again).collection_id == c.id
  end

  test "a collection served in pages is one collection, however many pages", %{req: req} do
    # Northwestern's API: each page lists its items and links the next page,
    # same title, its ampersand escaped as in HTML; five pages, past the
    # nesting limit
    item = &"#{@site}/aldridge:#{&1}/manifest.json"

    page = fn
      1 -> @collection
      n -> "#{@collection}?as=iiif&page=#{n}"
    end

    HTTPStub.stub(fn conn ->
      n =
        case conn.query_string do
          "as=iiif&page=" <> n -> String.to_integer(n)
          _ -> 1
        end

      json =
        cond do
          conn.request_path =~ "aldridge:" ->
            manifest("https://#{conn.host}#{conn.request_path}", "One of them")

          n < 5 ->
            next = String.replace(page.(n + 1), "&", "&amp;")
            collection("Aldridge Collection", [item.(n)], [next])

          true ->
            collection("Aldridge Collection", [item.(n)])
        end

      Req.Test.json(conn, json)
    end)

    expand(req)
    c = Repo.reload!(req).collection_id

    last =
      Enum.reduce(2..5, req, fn n, parent ->
        [next] =
          Repo.all(
            from r in ManifestRequest,
              where: r.parent_id == ^parent.id and like(r.url, "%page=%")
          )

        assert next.url == page.(n)
        expand(next)
        assert %{status: "collection", collection_id: ^c} = Repo.reload!(next)
        next
      end)

    assert last.url == page.(5)

    for r <- Repo.all(from r in ManifestRequest, where: like(r.url, "%aldridge:%")),
        do: assert(:ok = perform_job(IngestRequest, %{request_id: r.id}))

    # five items: the next pages aren't counted as items
    assert %{item_count: 5, ingested_count: 5, failed_count: 0, status: "done"} =
             Repo.get!(Collection, c)

    assert length(members(%{id: c})) == 5
    assert Repo.aggregate(from(x in Collection, where: x.kind == "iiif"), :count) == 1
  end

  test "a collection of collections isn't one; each of its collections is", %{req: req} do
    sub = "#{@site}/2/medical/manifest.json"
    m = "#{@site}/medical:1/manifest.json"

    serve(%{
      @collection => collection("Everything", [], [sub]),
      sub => collection("Medical", [m])
    })

    expand(req)
    assert Repo.reload!(req).collection_id == nil

    [child] = Repo.all(from r in ManifestRequest, where: r.parent_id == ^req.id)
    expand(child)

    assert %ManifestRequest{collection: %Collection{title: "Medical"}} =
             Repo.reload!(child) |> Repo.preload(:collection)
  end

  test "a member turned down counts against it; collect/2 for requests from before", %{req: req} do
    serve(%{@collection => collection("Maps", ["#{@site}/m1"])})
    expand(req)
    c = Repo.reload!(req) |> Repo.preload(:collection) |> Map.fetch!(:collection)
    [m1] = Repo.all(from r in ManifestRequest, where: r.parent_id == ^req.id)
    {:ok, _} = ManifestRequests.reject(m1, "admin")
    assert %{failed_count: 1, status: "done"} = Repo.reload!(c)

    # a collection request expanded before collections were made: made now,
    # from its members (one that is a manifest is enough)
    old =
      Repo.insert!(%ManifestRequest{
        public_id: "old1",
        url: "#{@site}/old",
        institution_id: req.institution_id,
        status: "collection",
        label: "Old"
      })

    Repo.insert!(%Item{id: "old-item", manifest_url: "#{@site}/old-item"})

    Repo.insert!(%ManifestRequest{
      public_id: "old2",
      url: "#{@site}/old-item",
      institution_id: req.institution_id,
      status: "queued",
      item_id: "old-item",
      parent_id: old.id
    })

    assert {:ok, %Collection{title: "Old", item_count: 1, status: "done"} = made} =
             ManifestRequests.collect(old)

    assert members(made) == ["old-item"]

    # one that only listed collections: none
    only =
      Repo.insert!(%ManifestRequest{
        public_id: "old3",
        url: "#{@site}/only",
        institution_id: req.institution_id,
        status: "collection"
      })

    Repo.insert!(%ManifestRequest{
      public_id: "old4",
      url: "#{@site}/sub",
      institution_id: req.institution_id,
      status: "collection",
      parent_id: only.id
    })

    assert ManifestRequests.collect(only) == :none
  end

  test "for_iiif keeps one collection per link, its title current; kinds' rules" do
    a = Collections.for_iiif("https://x.org/c", "A")
    assert Collections.for_iiif("https://x.org/c", "A").id == a.id
    assert %{title: "B", slug: slug} = Collections.for_iiif("https://x.org/c", "B")
    # the slug stays
    assert slug == a.slug
    # no title: named by its link
    assert %{title: "https://x.org/d", slug: "https-x-org-d-" <> _} =
             Collections.for_iiif("https://x.org/d", nil)

    assert Collections.iiif_slug("https://x.org/e", "—") =~ ~r/^collection-[0-9a-f]{6}$/

    # a digital-collections collection still needs its filter; a IIIF one doesn't
    refute Collection.changeset(%Collection{}, %{slug: "s"}).valid?
    assert Collection.changeset(%Collection{kind: "iiif"}, %{slug: "s"}).valid?
    refute Collection.changeset(%Collection{}, %{slug: "s", filter: "f", kind: "other"}).valid?
  end
end
