defmodule GlamScribe.InstitutionsTest do
  use GlamScribe.DataCase, async: true
  use Oban.Testing, repo: GlamScribe.Repo

  import GlamScribe.LibraryFixtures

  alias GlamScribe.{Institutions, Repo}
  alias GlamScribe.Library.{Institution, Item, ManifestRequest, Page}
  alias GlamScribe.Workers.IngestRequest

  doctest GlamScribe.Institutions

  describe "domain_for_host/1 and domain_for_url/1" do
    test "registrable domains" do
      for {host, domain} <- [
            {"figgy.princeton.edu", "princeton.edu"},
            {"iiif.harvardx.harvard.edu", "harvard.edu"},
            {"collections.library.yale.edu", "yale.edu"},
            {"yale.edu", "yale.edu"},
            {"www.wellcomecollection.org", "wellcomecollection.org"},
            {"iiif.example.org", "iiif.example.org"}
          ] do
        assert Institutions.domain_for_host(host) == domain, host
      end

      assert Institutions.domain_for_host(nil) == nil

      assert Institutions.domain_for_url("https://figgy.princeton.edu/x/manifest") ==
               "princeton.edu"

      assert Institutions.domain_for_url("not a url at all %%") == nil
      assert Institutions.domain_for_url("/relative") == nil
      assert Institutions.domain_for_url(nil) == nil
    end
  end

  describe "validate_request_url/1" do
    test "accepts https links on .edu hosts" do
      for url <- [
            "https://figgy.princeton.edu/concern/scanned_resources/abc/manifest",
            "https://iiif.harvardx.harvard.edu/manifests/drs:123",
            "  https://collections.library.yale.edu/manifests/2002826  ",
            "HTTPS://Collections.Library.Yale.EDU/manifests/1",
            "https://digital.library.upenn.edu:443/iiif/manifest.json?x=1",
            "https://xn--bcher-kva.edu/manifest"
          ] do
        assert {:ok, %{url: normalised, domain: domain}} = Institutions.validate_request_url(url),
               url

        assert String.starts_with?(normalised, "https://")
        assert String.ends_with?(domain, ".edu")
      end

      assert {:ok, %{url: "https://digital.library.upenn.edu/iiif/manifest.json?x=1"}} =
               Institutions.validate_request_url(
                 "https://digital.library.upenn.edu:443/iiif/manifest.json?x=1"
               )
    end

    test "accepts any public website, not only .edu ones" do
      for {url, domain} <- [
            {"https://iiif.bodleian.ox.ac.uk/iiif/manifest/x.json", "iiif.bodleian.ox.ac.uk"},
            {"https://www.e-codices.unifr.ch/metadata/iiif/x/manifest.json",
             "e-codices.unifr.ch"},
            {"https://gallica.bnf.fr/iiif/ark:/12148/x/manifest.json", "gallica.bnf.fr"},
            {"https://example.com/manifest", "example.com"},
            {"https://evil.edu.example.com/manifest", "evil.edu.example.com"}
          ] do
        assert {:ok, %{domain: ^domain}} = Institutions.validate_request_url(url), url
      end
    end

    test "refuses everything else, with a reason" do
      for {url, reason} <- [
            {"", :blank},
            {"   ", :blank},
            {nil, :blank},
            {"https://" <> String.duplicate("a", 2000) <> ".edu/", :invalid},
            {"not a url", :invalid},
            {"https://exa mple.edu/m", :invalid},
            {"//princeton.edu/manifest", :invalid},
            {"http://figgy.princeton.edu/manifest", :not_https},
            {"ftp://figgy.princeton.edu/manifest", :not_https},
            {"javascript:alert(1)", :invalid},
            {"https://user:pw@figgy.princeton.edu/manifest", :credentials},
            {"https://user@figgy.princeton.edu/manifest", :credentials},
            {"https://figgy.princeton.edu:8443/manifest", :port},
            {"https://figgy.princeton.edu:80/manifest", :port},
            {"https://figgy.princeton.edu./manifest", :not_public},
            {"https://edu/manifest", :not_public},
            {"https://.edu/manifest", :not_public},
            {"https://127.0.0.1/manifest", :not_public},
            {"https://10.0.0.1/manifest", :not_public},
            {"https://[::1]/manifest", :not_public},
            {"https://[fdaa::3]/manifest", :not_public},
            {"https://localhost/manifest", :not_public},
            {"https://foo.localhost/manifest", :not_public},
            {"https://glamscribe-db.internal/manifest", :not_public},
            {"https://glamscribe.flycast/manifest", :not_public},
            {"https://printer.local/manifest", :not_public},
            {"https://foo_bar.edu/manifest", :not_public},
            {"https://-bad.edu/manifest", :not_public},
            {"https://princetonedu/manifest", :not_public},
            {"https://x.123/manifest", :not_public}
          ] do
        assert Institutions.validate_request_url(url) == {:error, reason}, inspect(url)
        assert is_binary(Institutions.error_message(reason))
      end
    end
  end

  describe "institutions" do
    test "the migration seeds Princeton as approved" do
      assert %Institution{status: "approved", name: "Princeton University"} =
               Institutions.get_by_domain("princeton.edu")
    end

    test "ensure_requested/1 creates a pending institution once" do
      inst = Institutions.ensure_requested("yale.edu")
      assert %Institution{status: "pending", name: "Yale", approved_at: nil} = inst
      assert Institutions.ensure_requested("yale.edu").id == inst.id
      assert Institutions.get!(inst.id).domain == "yale.edu"
    end

    test "ensure_approved/2 creates, keeps, or approves" do
      assert Institutions.ensure_approved(nil, "x") == nil

      new = Institutions.ensure_approved("brown.edu", "admin@example.com")
      assert %{status: "approved", approved_by: "admin@example.com"} = new
      assert new.approved_at
      assert Institutions.ensure_approved("brown.edu", "other").approved_by == "admin@example.com"

      pending = Institutions.ensure_requested("cornell.edu")
      {:ok, req} = request(pending, "https://iiif.cornell.edu/m1")

      approved = Institutions.ensure_approved("cornell.edu", "admin@example.com")
      assert approved.id == pending.id
      assert approved.status == "approved"
      assert_enqueued(worker: IngestRequest, args: %{request_id: req.id})
    end

    test "approve/2 enqueues pending requests; reject/2 rejects them" do
      a = Institutions.ensure_requested("a-school.edu")
      {:ok, r1} = request(a, "https://iiif.a-school.edu/1")
      {:ok, r2} = request(a, "https://iiif.a-school.edu/2")

      {:ok, a} = Institutions.approve(a, "admin@example.com")
      assert a.status == "approved"
      assert_enqueued(worker: IngestRequest, args: %{request_id: r1.id})
      assert_enqueued(worker: IngestRequest, args: %{request_id: r2.id})

      b = Institutions.ensure_requested("b-school.edu")
      {:ok, r3} = request(b, "https://iiif.b-school.edu/1")

      queued =
        Repo.insert!(%ManifestRequest{
          public_id: "q",
          url: "https://iiif.b-school.edu/2",
          institution_id: b.id,
          status: "queued"
        })

      {:ok, b} = Institutions.reject(b, "admin@example.com")
      assert b.status == "rejected"
      assert %{status: "rejected", decided_by: "admin@example.com"} = Repo.reload(r3)
      assert Repo.reload(queued).status == "queued"
      refute_enqueued(worker: IngestRequest, args: %{request_id: r3.id})
    end

    test "rename/2 validates the name" do
      inst = Institutions.ensure_requested("tufts.edu")
      assert {:ok, %{name: "Tufts University"}} = Institutions.rename(inst, "  Tufts University ")
      assert {:error, cs} = Institutions.rename(inst, "")
      assert %{name: [_]} = errors_on(cs)
      assert {:error, _} = Institutions.rename(inst, String.duplicate("x", 121))
    end
  end

  describe "listings" do
    test "list_all/0, list_pending/1 and with_items/0" do
      princeton = Institutions.get_by_domain("princeton.edu")
      item!(id: "p-item", pages: 1) |> set_institution(princeton)
      item!(id: "gold-item", pages: 1, status: "gold") |> set_institution(princeton)

      pending = Institutions.ensure_requested("zed.edu")
      for n <- 1..4, do: {:ok, _} = request(pending, "https://iiif.zed.edu/#{n}")
      rejected = Institutions.ensure_requested("rej.edu")
      {:ok, _} = Institutions.reject(rejected, "a")

      all = Institutions.list_all()
      assert [%{institution: %{domain: "zed.edu"}, pending: 4, items: 0} | _] = all
      assert %{items: 1, pending: 0} = Enum.find(all, &(&1.institution.domain == "princeton.edu"))
      assert List.last(all).institution.status == "rejected"

      assert [%{institution: %{domain: "zed.edu"}, pending: 4, sample_urls: urls}] =
               Institutions.list_pending(2)

      assert urls == ["https://iiif.zed.edu/4", "https://iiif.zed.edu/3"]

      assert [%{domain: "princeton.edu", name: "Princeton University", items: 1}] =
               Institutions.with_items()
    end

    test "with_waiting_pages/0 counts offered and leased pages of approved institutions" do
      princeton = Institutions.get_by_domain("princeton.edu")
      item = item!(id: "w-item", pages: 3) |> set_institution(princeton)

      Repo.update_all(from(p in Page, where: p.item_id == ^item.id and p.canvas_index < 2),
        set: [status: "offered"]
      )

      # summed over the institution's items
      second = item!(id: "w-second", pages: 1) |> set_institution(princeton)
      Repo.update_all(from(p in Page, where: p.item_id == ^second.id), set: [status: "leased"])

      pending = Institutions.ensure_requested("pend.edu")
      other = item!(id: "w-other", pages: 1) |> set_institution(pending)
      Repo.update_all(from(p in Page, where: p.item_id == ^other.id), set: [status: "offered"])

      assert Institutions.with_waiting_pages() == [
               %{domain: "princeton.edu", name: "Princeton University", waiting: 3}
             ]
    end

    test "open_pages_per_item/0: open and finished pages of each item with work left" do
      princeton = Institutions.get_by_domain("princeton.edu")
      item = item!(id: "o-item", pages: 4) |> set_institution(princeton)
      Repo.update_all(from(p in Page, where: p.item_id == ^item.id), set: [status: "offered"])

      Repo.update_all(from(p in Page, where: p.item_id == ^item.id and p.canvas_index == 0),
        set: [status: "leased"]
      )

      Repo.update_all(from(p in Page, where: p.item_id == ^item.id and p.canvas_index == 1),
        set: [status: "done"]
      )

      # no institution, still listed; an item with nothing open isn't
      loose = item!(id: "o-loose", pages: 1)
      Repo.update_all(from(p in Page, where: p.item_id == ^loose.id), set: [status: "offered"])
      finished = item!(id: "o-finished", pages: 1)
      Repo.update_all(from(p in Page, where: p.item_id == ^finished.id), set: [status: "done"])

      assert Institutions.open_pages_per_item() |> Enum.sort_by(& &1.item_id) == [
               %{
                 item_id: "o-item",
                 label: item.label,
                 institution_id: princeton.id,
                 open: 3,
                 done: 1
               },
               %{item_id: "o-loose", label: loose.label, institution_id: nil, open: 1, done: 0}
             ]
    end

    test "preference_ids/1: nil for no preference; only approved domains" do
      princeton = Institutions.get_by_domain("princeton.edu")
      Institutions.ensure_requested("pend.edu")

      assert Institutions.preference_ids(nil) == nil
      assert Institutions.preference_ids([]) == nil

      assert Institutions.preference_ids([" Princeton.EDU ", "princeton.edu", 7]) == [
               princeton.id
             ]

      assert Institutions.preference_ids(["pend.edu", "unknown.edu"]) == []
    end
  end

  defp request(inst, url) do
    Repo.insert(%ManifestRequest{
      public_id: Base.url_encode64(:crypto.strong_rand_bytes(9)),
      url: url,
      institution_id: inst.id
    })
  end

  defp set_institution(%Item{} = item, inst) do
    Repo.update_all(from(i in Item, where: i.id == ^item.id), set: [institution_id: inst.id])
    Repo.reload(item)
  end
end
