defmodule GlamScribe.VolunteerHardeningTest do
  @moduledoc """
  The checks `Volunteer.submit/4` and `submit_route/4` make before anything
  is stored, the agreement rules for untrusted (browser-only) tokens,
  suspension, rollback and reserved names.
  """
  # some tests change the Volunteer app env
  use GlamScribe.DataCase, async: false

  import Ecto.Query

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Contribution

  @browser "browser-lighton3-1b"
  @print %{
    "scripts" => ["latin"],
    "material" => "printed",
    "layout" => "simple",
    "has_text" => true,
    "rotate" => 0
  }
  @blank %{@print | "has_text" => false}

  defp replicate_twice,
    do:
      GlamScribe.TestEnv.put_env(
        Volunteer,
        Keyword.put(Volunteer.config(), :untrusted_replication, 2)
      )

  setup do
    item =
      GlamScribe.LibraryFixtures.item!(
        id: "item-h",
        pages: 0,
        pipeline: "auto",
        route: %{"expected_scripts" => ["latin"], "direction" => "ltr"}
      )

    pages =
      for i <- 0..2 do
        Repo.insert!(%Page{
          item_id: item.id,
          canvas_index: i,
          image_service: "https://iiif.example.org/h#{i}",
          width: 1000,
          height: 1400,
          status: "pending"
        })
      end

    Volunteer.offer_item(item.id)
    on_exit(fn -> Application.delete_env(:glam_scribe, Volunteer) end)
    %{item: item, pages: pages}
  end

  defp route_all(pipeline) do
    Repo.update_all(Page, set: [route: %{"pipeline" => pipeline}])
    :ok
  end

  defp reading(text, pipeline \\ @browser),
    do: %{"text" => text, "pipeline" => pipeline, "provenance" => %{"runtime" => "test"}}

  defp browser_lease(worker, opts \\ []),
    do: Volunteer.lease(worker, [pipelines: [@browser], browser_only: true] ++ opts)

  defp browser_submit(worker, id, attrs, opts \\ []),
    do: Volunteer.submit(worker, id, attrs, [browser_only: true] ++ opts)

  describe "submit requires a live lease held by the caller" do
    setup do: route_all(@browser)

    test "a page nobody leased can't be submitted to", %{pages: [p | _]} do
      assert {:error, :not_leased} = browser_submit("mallory", p.id, reading("spam"))
      assert Repo.get!(Page, p.id).text == nil
    end

    test "someone else's lease is refused" do
      {:ok, u} = browser_lease("alice")
      assert {:error, :not_leased} = browser_submit("mallory", u.page_id, reading("spam"))
    end

    test "an expired lease is refused, even the caller's own" do
      {:ok, u} = browser_lease("alice")
      later = DateTime.add(DateTime.utc_now(), Volunteer.lease_seconds() + 1)

      assert {:error, :lease_expired} =
               browser_submit("alice", u.page_id, reading("late"), now: later)
    end

    test "a page settled while leased refuses the submission", %{pages: _} do
      {:ok, u} = browser_lease("alice")
      Repo.update_all(from(p in Page, where: p.id == ^u.page_id), set: [status: "done"])
      assert {:error, :already_settled} = browser_submit("alice", u.page_id, reading("x"))
    end

    test "unknown pages are not found" do
      assert {:error, :not_found} = Volunteer.submit("alice", -1, reading("x"))
      assert {:error, :not_found} = Volunteer.submit("alice", "1", reading("x"))
    end
  end

  describe "submit requires a route the token may run" do
    test "an unrouted page can't be read" do
      # trusted callers (pipelines: nil) can lease unrouted pages
      {:ok, u} = Volunteer.lease("alice")
      assert {:error, :unrouted} = Volunteer.submit("alice", u.page_id, reading("x"))
    end

    test "a browser-only token can't submit for a command-line pipeline" do
      route_all("chandra-page")
      # leased by a trusted call, then submitted with a browser token
      {:ok, u} = Volunteer.lease("tab", pipelines: ["chandra-page"])

      assert {:error, :pipeline_not_allowed} =
               browser_submit("tab", u.page_id, reading("x", "chandra-page"))

      assert {:ok, %{status: "accepted"}} =
               Volunteer.submit("tab", u.page_id, reading("x", "chandra-page"))
    end

    test "the submitted pipeline must be the leased route's" do
      route_all(@browser)
      {:ok, u} = browser_lease("alice")

      for other <- ["browser-glm", "anything", "chandra-page"] do
        assert {:error, :pipeline_mismatch} =
                 browser_submit("alice", u.page_id, reading("x", other))
      end

      assert {:error, %Ecto.Changeset{}} =
               browser_submit("alice", u.page_id, Map.delete(reading("x"), "pipeline"))

      assert Repo.get!(Page, u.page_id).leased_by == "alice"
    end
  end

  describe "submissions are typed" do
    setup do
      route_all(@browser)
      {:ok, u} = browser_lease("alice")
      %{u: u}
    end

    defp invalid(u, attrs) do
      assert {:error, %Ecto.Changeset{} = cs} = browser_submit("alice", u.page_id, attrs)
      assert Repo.get!(Page, u.page_id).leased_by == "alice"
      GlamScribe.Volunteer.Submission.errors(cs)
    end

    defp region(fields), do: Map.merge(%{"bbox" => [0, 0, 10, 10], "label" => "text"}, fields)

    test "region fields with the wrong type are refused", %{u: u} do
      for fields <- [
            %{"text" => %{"x" => 1}},
            %{"text" => String.duplicate("a", 50_001)},
            %{"order" => "first"},
            %{"order" => 1.5},
            %{"score" => 1.5},
            %{"score" => "high"},
            %{"model" => ["m"]},
            %{"model" => String.duplicate("m", 101)},
            %{"tier" => 99},
            %{"flags" => "repetition"},
            %{"flags" => [1]},
            %{"flags" => List.duplicate("f", 21)},
            %{"flags" => [String.duplicate("f", 41)]},
            %{"area" => 2},
            %{"raw_label" => String.duplicate("r", 41)},
            %{"attempts" => "tried"},
            %{"attempts" => [%{"tier" => "one"}]},
            %{"attempts" => [%{"confidence" => %{"mean_logprob" => "low"}}]},
            %{"attempts" => List.duplicate(%{"tier" => 1}, 11)},
            %{"bbox" => [0, 0, 10, 5000]},
            %{"bbox" => [-500, 0, 10, 10]},
            %{"bbox" => [10, 0, 5, 10]},
            %{"bbox" => [0, 0, 10]},
            %{"bbox" => nil},
            %{"label" => nil},
            %{"label" => 7}
          ] do
        errors = invalid(u, Map.put(reading("T"), "regions", [region(fields)]))
        assert %{regions: [_]} = errors, "expected #{inspect(fields)} to be refused"
      end
    end

    test "regions must be a list of at most 500 maps", %{u: u} do
      assert %{regions: _} =
               invalid(u, Map.put(reading("T"), "regions", %{"bbox" => [1, 2, 3, 4]}))

      assert %{regions: _} = invalid(u, Map.put(reading("T"), "regions", ["not a region"]))

      many = for i <- 1..501, do: region(%{"order" => i})
      assert %{regions: [msg]} = invalid(u, Map.put(reading("T"), "regions", many))
      assert msg =~ "500"
    end

    test "text is required and capped", %{u: u} do
      assert %{text: _} = invalid(u, reading(nil))
      assert %{text: _} = invalid(u, reading(%{"not" => "text"}))
      assert %{text: [msg]} = invalid(u, reading(String.duplicate("a", 200_001)))
      assert msg =~ "200000"
    end

    test "known provenance keys must have their types", %{u: u} do
      for prov <- [
            %{"elapsed_ms" => "slow"},
            %{"elapsed_ms" => -1},
            %{"runtime" => %{"x" => 1}},
            %{"runtime" => String.duplicate("r", 101)},
            %{"new_tokens" => 1.5},
            %{"image_size" => [1, 2, 3]},
            %{"models" => [%{"name" => 1}]},
            %{"models" => "glm"},
            %{"tiers_used" => %{"1" => "one"}},
            %{"tiers_used" => Map.new(1..21, &{to_string(&1), 1})},
            %{"read" => %{"max_side" => "big"}},
            %{"read" => "page"}
          ] do
        assert %{provenance: _} = invalid(u, Map.put(reading("T"), "provenance", prov)),
               "expected #{inspect(prov)} to be refused"
      end

      assert %{provenance: _} = invalid(u, Map.put(reading("T"), "provenance", "fast"))
    end

    test "provenance is an allowlist; timings are whole milliseconds; the route is the page's",
         %{u: u} do
      route_all(@browser)
      Application.put_env(:glam_scribe, Volunteer, untrusted_replication: 1)

      prov = %{
        "runtime" => "transformers.js",
        "elapsed_ms" => 1.5,
        "layout_ms" => 10.4,
        "read" => %{"max_side" => 1540, "mode" => "page", "secret" => "x"},
        "models" => [%{"name" => "glm", "extra" => "y"}],
        "worker" => "someone else",
        "route" => %{"pipeline" => "evil"},
        "evil" => %{"nested" => true}
      }

      {:ok, c} = browser_submit("alice", u.page_id, Map.put(reading("T"), "provenance", prov))
      assert c.provenance["elapsed_ms"] == 2 and c.provenance["layout_ms"] == 10
      assert c.provenance["read"] == %{"max_side" => 1540, "mode" => "page"}
      assert c.provenance["models"] == [%{"name" => "glm"}]
      refute Map.has_key?(c.provenance, "evil") or Map.has_key?(c.provenance, "route")

      stats = Repo.get!(Page, u.page_id).stats
      assert stats["worker"] == "alice"
      assert stats["route"] == %{"pipeline" => @browser}
      assert GlamScribeWeb.UI.secs(stats["elapsed_ms"]) == "0.0s"
    end
  end

  # with untrusted_replication 2 (the default, 1, accepts a single reading)
  describe "untrusted readings need agreement" do
    setup do
      route_all(@browser)
      replicate_twice()
    end

    test "one browser reading waits; a second, agreeing one is accepted" do
      {:ok, u} = browser_lease("bea", item_id: "item-h")
      {:ok, c1} = browser_submit("bea", u.page_id, reading("The quick brown fox"))
      assert c1.status == "submitted"

      page = Repo.get!(Page, u.page_id)
      assert page.status == "offered" and page.replication == 2 and page.text == nil

      # bea can't take it again; another volunteer can
      {:ok, other} = browser_lease("bea", item_id: "item-h")
      refute other.page_id == u.page_id
      {:ok, u2} = browser_lease("cy", item_id: "item-h")
      assert u2.page_id == u.page_id

      {:ok, _} = browser_submit("cy", u.page_id, reading("The quick brown fox"))
      page = Repo.get!(Page, u.page_id)
      assert page.status == "done" and page.text == "The quick brown fox"
      assert Repo.reload!(c1).status == "accepted"
    end

    test "a trusted reading is accepted alone" do
      {:ok, u} = Volunteer.lease("lab", pipelines: [@browser])
      {:ok, c} = Volunteer.submit("lab", u.page_id, reading("Trusted"))
      assert c.status == "accepted"
      assert Repo.get!(Page, u.page_id).replication == 1
    end

    test "a trusted reading that agrees with a pending browser one settles the page" do
      {:ok, u} = browser_lease("bea")
      {:ok, _} = browser_submit("bea", u.page_id, reading("Same text here"))
      {:ok, _} = Volunteer.lease("lab", pipelines: [@browser])
      {:ok, c} = Volunteer.submit("lab", u.page_id, reading("Same text here"))
      assert c.status == "accepted"
      assert Repo.get!(Page, u.page_id).stats["contributions"] == 2
    end

    test "untrusted_replication is configurable" do
      Application.put_env(:glam_scribe, Volunteer, untrusted_replication: 1)
      {:ok, u} = browser_lease("bea")
      assert {:ok, %{status: "accepted"}} = browser_submit("bea", u.page_id, reading("Alone"))
    end

    test "gold pages are scored, whatever the token" do
      gold =
        Repo.insert!(%Page{
          item_id: "item-h",
          canvas_index: 50,
          image_service: "https://iiif.example.org/g",
          status: "gold",
          gold_text: "Known",
          route: %{"pipeline" => @browser}
        })

      {:ok, u} = browser_lease("bea", gold: true)
      assert u.page_id == gold.id
      assert {:ok, %{status: "gold"}} = browser_submit("bea", gold.id, reading("Known"))
      assert Repo.get!(Page, gold.id).status == "gold"
    end
  end

  describe "route submissions" do
    defp route_lease(worker, opts \\ []),
      do: Volunteer.lease(worker, [pipelines: [], tasks: ["route"]] ++ opts)

    test "need the caller's live lease on an unrouted, open page", %{pages: [p | _]} do
      assert {:error, :not_leased} = Volunteer.submit_route("eve", p.id, @print)

      {:ok, u} = route_lease("ada")
      assert {:error, :not_leased} = Volunteer.submit_route("eve", u.page_id, @print)

      later = DateTime.add(DateTime.utc_now(), Volunteer.lease_seconds() + 1)

      assert {:error, :lease_expired} =
               Volunteer.submit_route("ada", u.page_id, @print, now: later)

      assert {:error, :not_found} = Volunteer.submit_route("ada", "x", @print)
    end

    test "never touch a finished page's text or status", %{pages: [p | _]} do
      # a page read by our own pipeline keeps its route in stats, not `route`
      Repo.update_all(from(x in Page, where: x.id == ^p.id),
        set: [
          status: "done",
          text: "Local text",
          stats: %{"route" => %{"pipeline" => "lighton4b"}},
          leased_by: "ada",
          lease_expires_at: DateTime.add(DateTime.utc_now(), 600, :second)
        ]
      )

      assert {:error, :not_workable} = Volunteer.submit_route("ada", p.id, @blank)
      page = Repo.get!(Page, p.id)
      assert page.status == "done" and page.text == "Local text" and page.route == nil
    end

    test "a trusted 'none' finishes the page at once" do
      {:ok, u} = route_lease("lab")

      assert {:ok, %{"pipeline" => "none", "status" => "routed"}} =
               Volunteer.submit_route("lab", u.page_id, @blank)

      page = Repo.get!(Page, u.page_id)
      assert page.status == "done" and page.text == "" and page.pipeline == "volunteer:none"
    end

    test "an untrusted 'none' is a proposal, checked by reading the page" do
      {:ok, u} = route_lease("bea", item_id: "item-h")

      assert {:ok, %{"pipeline" => "none", "status" => "proposed"}} =
               Volunteer.submit_route("bea", u.page_id, @blank, browser_only: true)

      page = Repo.get!(Page, u.page_id) |> Repo.preload(:item)
      assert page.status == "offered" and page.text == nil
      assert page.route_proposal["routed_by"] == "bea"

      # routed for reading as its kind of page would be with text
      check = page.route
      assert check["check"] == "blank" and check["routed_by"] == "bea"
      assert String.starts_with?(check["pipeline"], "browser-") and check["has_text"]

      assert check ==
               GlamScribe.PageRouter.blank_check(
                 page.route_proposal,
                 %{language: page.item.route["language"], metadata: page.item.metadata},
                 Volunteer.book_kind("item-h")
               )

      # nobody sorts it again
      {:ok, next} = route_lease("cy", item_id: "item-h")
      refute next.page_id == u.page_id

      # a reader finds nothing: done, as blank
      {:ok, r} = Volunteer.lease("lab", pipelines: [check["pipeline"]], item_id: "item-h")
      assert r.page_id == u.page_id and r.route["check"] == "blank"

      assert {:ok, %{status: "accepted"}} =
               Volunteer.submit("lab", u.page_id, reading("", check["pipeline"]))

      page = Repo.get!(Page, u.page_id)
      assert page.status == "done" and page.text == ""
    end

    test "a blank page is checked as the kind of page the rest of its book is" do
      assert Volunteer.book_kind("item-h") == %{}

      # two pages sorted as print (one by hand, which records no kind)
      {:ok, a} = route_lease("ann", item_id: "item-h")
      {:ok, print} = Volunteer.submit_route("ann", a.page_id, @print)

      Repo.update_all(from(p in Page, where: p.item_id == "item-h" and p.canvas_index == 2),
        set: [route: %{"pipeline" => @browser, "routed_by" => "operator"}]
      )

      assert Volunteer.book_kind("item-h") == %{"material" => "printed", "scripts" => ["latin"]}

      # a blank page shows no material and no script
      {:ok, u} = route_lease("bea", item_id: "item-h")
      blank = %{@blank | "material" => "none", "scripts" => []}
      {:ok, _} = Volunteer.submit_route("bea", u.page_id, blank, browser_only: true)

      check = Repo.get!(Page, u.page_id).route
      assert check["material"] == "printed" and check["check"] == "blank"
      assert check["pipeline"] == print["pipeline"] and check["reason"] == print["reason"]

      # a blank check isn't counted as the book's kind
      assert Volunteer.book_kind("item-h") == %{"material" => "printed", "scripts" => ["latin"]}
    end

    test "a reading that finds text on a page sorted as blank is kept" do
      {:ok, u} = route_lease("bea", item_id: "item-h")
      {:ok, _} = Volunteer.submit_route("bea", u.page_id, @blank, browser_only: true)
      p = Repo.get!(Page, u.page_id).route["pipeline"]

      {:ok, _} = Volunteer.lease("lab", pipelines: [p], item_id: "item-h")
      {:ok, _} = Volunteer.submit("lab", u.page_id, reading("A colophon.", p))

      page = Repo.get!(Page, u.page_id)
      assert page.status == "done" and page.text == "A colophon."
    end

    test "the classification's input label is the coordinator's, not the worker's" do
      {:ok, u} = route_lease("ada")

      {:ok, route} =
        Volunteer.submit_route("ada", u.page_id, Map.put(@print, "input", "<script>"))

      assert route["input"] == "classification"
    end
  end

  describe "suspension" do
    test "a suspended account's token is refused until unsuspended" do
      {:ok, a, token} = Volunteer.register("Vandal")
      {:ok, a} = Volunteer.suspend_account(a.id, "admin@example.com")
      assert a.suspended_by == "admin@example.com"
      assert Volunteer.authenticate(token) == {:error, :suspended}
      assert Volunteer.worker_for_token(token) == :error

      {:ok, _} = Volunteer.unsuspend_account(a.id)
      assert {:ok, %{name: "Vandal"}} = Volunteer.authenticate(token)

      assert {:error, :not_found} = Volunteer.suspend_account(-1, "admin@example.com")
      assert {:error, :not_found} = Volunteer.unsuspend_account(-1)
    end

    test "list_accounts counts live readings and filters by name" do
      route_all(@browser)
      {:ok, _, _} = Volunteer.register("Bea")
      {:ok, _, _} = Volunteer.issue_cli_token("lab_1", "admin@example.com")
      {:ok, u} = browser_lease("Bea")
      {:ok, _} = browser_submit("Bea", u.page_id, reading("x"))

      assert [%{account: %{name: "lab_1"}, readings: 0}, %{account: %{name: "Bea"}, readings: 1}] =
               Volunteer.list_accounts()

      assert [%{account: %{name: "Bea"}}] = Volunteer.list_accounts(" be ")
      # LIKE wildcards are matched literally
      assert [%{account: %{name: "lab_1"}}] = Volunteer.list_accounts("_")
      assert Volunteer.list_accounts("%") == []
    end
  end

  describe "rollback" do
    setup do
      route_all(@browser)
      replicate_twice()
    end

    test "a page decided with the worker's reading goes back to volunteers, text cleared" do
      {:ok, u} = browser_lease("alice")
      {:ok, _} = browser_submit("alice", u.page_id, reading("Agreed text"))
      {:ok, _} = browser_lease("mallory")
      {:ok, _} = browser_submit("mallory", u.page_id, reading("Agreed text"))
      assert Repo.get!(Page, u.page_id).status == "done"

      assert {:ok, %{readings: 1, pages: 1, routes: 0}} = Volunteer.rollback_worker("mallory")

      page = Repo.get!(Page, u.page_id) |> Repo.preload(:contributions)
      assert page.status == "offered" and page.text == nil and page.pipeline == nil
      assert page.stats == %{} and page.regions == []
      statuses = Map.new(page.contributions, &{&1.worker, &1.status})
      assert statuses == %{"alice" => "submitted", "mallory" => "rejected"}
      assert Repo.get!(Item, "item-h").status == "processing"

      # mallory's reading no longer blocks a fresh one agreeing with alice's
      {:ok, _} = browser_lease("cy")
      {:ok, _} = browser_submit("cy", u.page_id, reading("Agreed text"))
      assert Repo.get!(Page, u.page_id).text == "Agreed text"
    end

    test "the other reading stands when it meets the page's replication on its own" do
      {:ok, u} = Volunteer.lease("lab", pipelines: [@browser])
      {:ok, _} = browser_lease("mallory")
      Repo.update_all(from(p in Page, where: p.id == ^u.page_id), set: [replication: 2])

      Repo.update_all(from(p in Page, where: p.id == ^u.page_id),
        set: [leased_by: "lab", lease_expires_at: DateTime.add(DateTime.utc_now(), 600, :second)]
      )

      {:ok, _} = Volunteer.submit("lab", u.page_id, reading("Trusted text"))
      {:ok, _} = browser_lease("mallory")
      {:ok, _} = browser_submit("mallory", u.page_id, reading("Trusted text"))
      assert Repo.get!(Page, u.page_id).status == "done"

      # an admin lowers the bar for this page: the trusted reading stands alone
      Repo.update_all(from(p in Page, where: p.id == ^u.page_id), set: [replication: 1])
      {:ok, _} = Volunteer.rollback_worker("mallory")

      page = Repo.get!(Page, u.page_id)
      assert page.status == "done" and page.text == "Trusted text"
      assert page.stats["worker"] == "lab"
    end

    test "disputed pages are settled again without the worker" do
      {:ok, u} = browser_lease("alice")
      {:ok, _} = browser_submit("alice", u.page_id, reading("The real words on the page"))
      {:ok, _} = browser_lease("mallory")
      {:ok, _} = browser_submit("mallory", u.page_id, reading("Spam spam spam spam"))
      assert Repo.get!(Page, u.page_id).status == "disputed"

      {:ok, %{pages: 1}} = Volunteer.rollback_worker("mallory")
      page = Repo.get!(Page, u.page_id)
      assert page.status == "offered" and page.error == nil
    end

    test "pages read since by our own pipeline, and gold pages, are left alone" do
      {:ok, u} = browser_lease("mallory")
      {:ok, c} = browser_submit("mallory", u.page_id, reading("x"))

      Repo.update_all(from(p in Page, where: p.id == ^u.page_id),
        set: [status: "done", pipeline: "glm", text: "Local"]
      )

      {:ok, %{readings: 1, pages: 0}} = Volunteer.rollback_worker("mallory")
      assert Repo.reload!(c).status == "rejected"
      assert Repo.get!(Page, u.page_id).text == "Local"

      gold =
        Repo.insert!(%Page{
          item_id: "item-h",
          canvas_index: 60,
          status: "gold",
          gold_text: "Known",
          route: %{"pipeline" => @browser}
        })

      {:ok, _} = browser_lease("mallory", gold: true)
      {:ok, g} = browser_submit("mallory", gold.id, reading("Known"))
      {:ok, %{readings: 0}} = Volunteer.rollback_worker("mallory")
      assert Repo.reload!(g).status == "gold"
    end

    test "routes the worker decided are undone", %{pages: [p0, p1, p2]} do
      Repo.update_all(Page, set: [route: nil])
      sort = &Volunteer.lease(&1, pipelines: [], tasks: ["route"], item_id: "item-h")

      # p0: routed to a reading pipeline, and read (pending) under that route
      {:ok, %{page_id: id0}} = sort.("mallory")
      assert id0 == p0.id
      {:ok, r0} = Volunteer.submit_route("mallory", p0.id, @print)
      {:ok, _} = Volunteer.lease("lab", pipelines: [r0["pipeline"]])
      Repo.update_all(from(p in Page, where: p.id == ^p0.id), set: [replication: 2])
      {:ok, pending} = Volunteer.submit("lab", p0.id, reading("x", r0["pipeline"]))

      # p1: finished as blank by mallory
      {:ok, %{page_id: id1}} = sort.("mallory")
      assert id1 == p1.id
      {:ok, _} = Volunteer.submit_route("mallory", p1.id, @blank)

      # p2: mallory's pending "none" proposal
      {:ok, %{page_id: id2}} = sort.("mallory")
      assert id2 == p2.id
      {:ok, _} = Volunteer.submit_route("mallory", p2.id, @blank, browser_only: true)

      # (the proposal's reading route is mallory's too)
      assert {:ok, %{routes: 3}} = Volunteer.rollback_worker("mallory")

      for id <- [p0.id, p1.id] do
        page = Repo.get!(Page, id)
        assert page.status == "offered" and page.route == nil and page.text == nil
      end

      assert Repo.reload!(pending).status == "superseded"
      p2 = Repo.get!(Page, p2.id)
      assert p2.route_proposal == nil and p2.route == nil
      assert Repo.get!(Item, "item-h").status == "processing"
    end

    test "a library page since made a hidden gold page is left alone", %{pages: [p | _]} do
      {:ok, _} = Volunteer.lease("lab", pipelines: [@browser])
      {:ok, _} = Volunteer.submit("lab", p.id, reading("Read by lab"))
      Repo.update_all(from(x in Page, where: x.id == ^p.id), set: [gold_text: "Known"])

      assert {:ok, %{readings: 1, pages: 0}} = Volunteer.rollback_worker("lab")
      assert Repo.get!(Page, p.id).text == "Read by lab"
    end

    test "a worker with nothing to undo" do
      assert {:ok, %{readings: 0, pages: 0, routes: 0}} = Volunteer.rollback_worker("nobody")
    end
  end

  describe "reserved names" do
    test "official-looking names can't be registered, in any spelling" do
      for name <- ["admin", "Administrator", "PRINCETON", "Library", "mod-erator", "s.y.s.t.e.m"] do
        assert {:error, cs} = Volunteer.register(name)
        assert "That name is reserved." in errors_on(cs).name, name
      end

      assert {:error, _} = Volunteer.issue_cli_token("Admin", "admin@example.com")
      assert {:ok, _, _} = Volunteer.register("Adminton")
    end

    test "more can be configured" do
      Application.put_env(:glam_scribe, Volunteer, reserved_names: ["Firestone"])
      assert {:error, cs} = Volunteer.register("firestone")
      assert "That name is reserved." in errors_on(cs).name
      assert Volunteer.Account.reserved?("Fire Stone")
    end
  end

  describe "presence" do
    test "what a worker says it hosts is capped and typed" do
      junk = for i <- 1..100, do: "pipe-#{i}"

      Volunteer.lease("w",
        pipelines: junk ++ [String.duplicate("x", 65), 7, %{"a" => 1}],
        tasks: ["ocr", "route", "evil", "ocr", 3]
      )

      p = Repo.get!(Volunteer.Presence, "w")
      assert length(p.pipelines) == 32 and Enum.all?(p.pipelines, &(byte_size(&1) <= 64))
      assert p.tasks == ["ocr", "route"]

      Volunteer.lease("w2", pipelines: "glm", tasks: "ocr")
      p = Repo.get!(Volunteer.Presence, "w2")
      assert p.pipelines == [] and p.tasks == ["ocr"]
    end
  end

  test "a reading that cleans down to nothing is kept as an empty one, so the page moves on" do
    route_all(@browser)
    {:ok, u} = browser_lease("bea")

    # (LightOn's invented figure: no text on the page)
    assert {:ok, %Contribution{text: ""}} =
             browser_submit("bea", u.page_id, reading("![image](image_1.png)"))

    assert Repo.get!(Page, u.page_id).leased_by == nil
    # cleanup without a pipeline leaves texts alone
    assert Volunteer.clean(%{"text" => "x"}) == %{"text" => "x", "regions" => []}
  end

  test "the Number type keeps JSON numbers as sent" do
    alias GlamScribe.Volunteer.Number
    assert Number.type() == :float
    assert Number.cast(1) == {:ok, 1} and Number.cast(1.5) == {:ok, 1.5}
    assert Number.cast("1") == :error
    assert Number.load(2) == {:ok, 2} and Number.load("2") == :error
    assert Number.dump(2.5) == {:ok, 2.5} and Number.dump(nil) == :error
  end

  test "contributions keep their stored provenance types (Contribution changeset)" do
    cs = Contribution.changeset(%Contribution{}, %{text: String.duplicate("a", 200_001)})
    refute cs.valid?
  end
end
