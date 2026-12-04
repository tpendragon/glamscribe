defmodule GlamScribe.VolunteerTest do
  use GlamScribe.DataCase, async: true

  import Ecto.Query
  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  setup do
    item =
      item!(
        id: "item-1",
        label: "Book",
        pages: 0,
        pipeline: "auto",
        route: %{"expected_scripts" => ["latin"], "direction" => "ltr"}
      )

    pages =
      for i <- 0..2 do
        Repo.insert!(%Page{
          item_id: item.id,
          canvas_index: i,
          image_service: "https://iiif.example.org/p#{i}",
          status: "pending"
        })
      end

    %{item: item, pages: pages}
  end

  defp result(text), do: %{text: text, pipeline: "auto", provenance: %{"runtime" => "test"}}

  # a page must be routed before anyone may read it (gold pages too)
  defp route_pages(pipeline \\ "auto"),
    do: Repo.update_all(Page, set: [route: %{"pipeline" => pipeline}])

  describe "offering items" do
    test "an item with a hand-picked pipeline skips sorting: its pages are routed to it",
         %{item: item} do
      # (picked before volunteers read only in browsers: its browser copy)
      item |> Ecto.Changeset.change(pipeline: "chandra-page") |> Repo.update!()
      Volunteer.offer_item(item.id)

      assert Repo.all(Page) |> Enum.all?(&(&1.route["pipeline"] == "browser-chandra2"))
      assert Volunteer.lease("sorter", pipelines: [], tasks: ["route"]) == :none
      assert Volunteer.lease("tab", pipelines: ["browser-glm"]) == :none
      assert Volunteer.lease("cli", pipelines: ["chandra-page"]) == :none

      {:ok, u} = Volunteer.lease("tab", pipelines: ["browser-chandra2"])
      assert u.task == "ocr"

      assert u.route["pipeline"] == "browser-chandra2" and
               u.route["reason"] == "chosen for this item"

      assert u.route["read"] == GlamScribe.RoutingPolicy.usual_read("browser-chandra2")
    end

    test "an item sent to a browser model reads the way the routing table reads with it",
         %{item: item} do
      read = GlamScribe.RoutingPolicy.usual_read("browser-chandra2")
      assert %{"max_side" => _} = read

      item |> Ecto.Changeset.change(pipeline: "browser-chandra2") |> Repo.update!()
      Volunteer.offer_item(item.id)

      {:ok, u} = Volunteer.lease("tab", pipelines: ["browser-chandra2"])
      assert u.route["pipeline"] == "browser-chandra2" and u.route["read"] == read
    end

    test "re-offering supersedes earlier readings and lets their readers read again",
         %{item: item} do
      Volunteer.offer_item(item.id, 1, [0])
      route_pages()
      {:ok, u} = Volunteer.lease("alice")
      {:ok, c} = Volunteer.submit("alice", u.page_id, result("First"))
      assert Repo.get!(Page, u.page_id).status == "done"

      Volunteer.reoffer_item(item.id)

      assert Repo.reload!(c).status == "superseded"
      page = Repo.get!(Page, u.page_id)
      assert page.status == "offered" and page.route == nil

      # it needs sorting again, then alice may read it again
      assert {:ok, %{task: "route", page_id: id}} =
               Volunteer.lease("alice", tasks: ["route"], item_id: item.id)

      assert id == u.page_id

      {:ok, _} =
        Volunteer.submit_route("alice", id, %{
          "scripts" => ["latin"],
          "material" => "printed",
          "layout" => "simple",
          "has_text" => true,
          "rotate" => 0
        })

      route_pipeline = Repo.get!(Page, id).route["pipeline"]
      {:ok, again} = Volunteer.lease("alice", pipelines: [route_pipeline], item_id: item.id)
      assert again.page_id == id
      {:ok, c2} = Volunteer.submit("alice", id, %{result("Second") | pipeline: route_pipeline})
      assert c2.status == "accepted"
      assert Repo.get!(Page, id).text == "Second"
    end
  end

  test "nothing is leasable until an item is offered", %{item: item} do
    assert Volunteer.lease("alice") == :none
    Volunteer.offer_item(item.id)
    assert {:ok, unit} = Volunteer.lease("alice")
    assert unit.canvas_index == 0
    assert unit.expected_scripts == [:latin]
    assert unit.pipeline == "auto"
    assert unit.image_service == "https://iiif.example.org/p0"
    assert DateTime.diff(unit.lease_expires_at, DateTime.utc_now()) > 60
  end

  test "offer_item can limit to some pages and marks the item in progress", %{item: item} do
    assert {1, _} = Volunteer.offer_item(item.id, 1, [2])
    assert Repo.get_by!(Page, item_id: item.id, canvas_index: 2).status == "offered"
    assert Repo.get_by!(Page, item_id: item.id, canvas_index: 0).status == "pending"
    assert Repo.get!(Item, item.id).status == "processing"
  end

  test "workers only get items whose scripts they can read", %{item: item} do
    Volunteer.offer_item(item.id)

    ru =
      item!(id: "item-ru", pages: 0, route: %{"expected_scripts" => ["cyrillic"]})

    nohints =
      item!(id: "item-x", pages: 0)

    for it <- [ru, nohints] do
      Repo.insert!(%Page{
        item_id: it.id,
        canvas_index: 0,
        image_service: "https://iiif.example.org/#{it.id}"
      })

      Volunteer.offer_item(it.id)
    end

    route_pages("t")

    items = fn worker, scripts ->
      Stream.repeatedly(fn -> Volunteer.lease(worker, scripts: scripts) end)
      |> Stream.take_while(&match?({:ok, _}, &1))
      |> Stream.map(fn {:ok, u} ->
        {:ok, _} = Volunteer.submit(worker, u.page_id, %{text: "x"} |> Map.put(:pipeline, "t"))
        u.item_id
      end)
      |> Enum.uniq()
    end

    # a Latin-only browser model never sees the Russian item (and gets the
    # one-page item first: it's nearest to finished)
    assert items.("latin-reader", ["latin"]) == ["item-x", "item-1"]
    assert Volunteer.lease("latin-reader", scripts: ["latin"]) == :none
    {:ok, u} = Volunteer.lease("polyglot", scripts: ["latin", "cyrillic", "bogus"])
    assert u.item_id == "item-ru"
  end

  test "a mixed-script item needs a worker who reads every script; a null list matches anyone" do
    mixed =
      item!(id: "item-mixed", pages: 0, route: %{"expected_scripts" => ["latin", "greek"]})

    null =
      item!(id: "item-null", pages: 0, route: %{"expected_scripts" => nil})

    for it <- [mixed, null] do
      Repo.insert!(%Page{item_id: it.id, canvas_index: 0, image_service: "https://x/#{it.id}"})
      Volunteer.offer_item(it.id)
    end

    route_pages("t")
    {:ok, u} = Volunteer.lease("latin-reader", scripts: ["latin"])
    assert u.item_id == "item-null"
    {:ok, _} = Volunteer.submit("latin-reader", u.page_id, %{text: "x", pipeline: "t"})
    assert Volunteer.lease("latin-reader", scripts: ["latin"]) == :none

    {:ok, u} = Volunteer.lease("both", scripts: ["greek", "latin"])
    assert u.item_id == "item-mixed"
  end

  test "leases go to different workers and expire", %{item: item} do
    Volunteer.offer_item(item.id)
    now = DateTime.utc_now()
    {:ok, a} = Volunteer.lease("alice", now: now)
    {:ok, b} = Volunteer.lease("bob", now: now)
    refute a.page_id == b.page_id

    # alice asking again gets her own lease back, not a third page
    {:ok, a2} = Volunteer.lease("alice", now: now)
    assert a2.page_id == a.page_id

    # after expiry, carol can take alice's page
    later = DateTime.add(now, Volunteer.lease_seconds() + 1)
    {:ok, c} = Volunteer.lease("carol", now: later)
    assert c.page_id == a.page_id
  end

  test "a page with no text settles with an empty reading, not back to its reader",
       %{item: item} do
    Volunteer.offer_item(item.id, 1, [0])
    route_pages("browser-chandra2")
    {:ok, u} = Volunteer.lease("tab", pipelines: ["browser-chandra2"])

    # Chandra on a blank sheet: only an image, which cleans to no text
    blank =
      ~s(<div data-bbox="0 0 1000 1000" data-label="Image"><img alt="A blank sheet of paper."/></div>)

    assert {:ok, c} =
             Volunteer.submit("tab", u.page_id, %{result(blank) | pipeline: "browser-chandra2"})

    assert c.text == "" and c.status == "accepted"
    page = Repo.get!(Page, u.page_id)
    assert page.status == "done" and page.text == ""
    assert Volunteer.lease("tab", pipelines: ["browser-chandra2"]) == :none

    # a model that sends no text at all, too; a missing text is still refused
    Volunteer.offer_item(item.id, 1, [1])
    route_pages("auto")
    {:ok, u2} = Volunteer.lease("cli")
    assert {:error, cs} = Volunteer.submit("cli", u2.page_id, %{result("") | text: nil})
    assert %{text: ["can't be blank"]} = GlamScribe.Volunteer.Submission.errors(cs)
    assert {:ok, %{text: ""}} = Volunteer.submit("cli", u2.page_id, result(""))
  end

  test "a second reading of a page by the same worker is refused", %{item: item} do
    Volunteer.offer_item(item.id, 2, [0])
    route_pages()
    {:ok, u} = Volunteer.lease("alice")

    Repo.insert!(%GlamScribe.Volunteer.Contribution{
      page_id: u.page_id,
      worker: "alice",
      text: "earlier"
    })

    assert {:error, %Ecto.Changeset{errors: [page_id: _]}} =
             Volunteer.submit("alice", u.page_id, result("again"))
  end

  test "a single trusted contribution is accepted onto the page", %{item: item} do
    Volunteer.offer_item(item.id)
    route_pages()
    {:ok, unit} = Volunteer.lease("alice")
    assert {:ok, c} = Volunteer.submit("alice", unit.page_id, result("Hello world"))
    assert c.status == "accepted"

    page = Repo.get!(Page, unit.page_id)
    assert page.status == "done"
    assert page.text == "Hello world"
    assert page.pipeline == "volunteer:auto"
    assert page.stats["worker"] == "alice" and page.stats["runtime"] == "test"
    # the route it was leased under, not one the worker sent
    assert page.stats["route"] == %{"pipeline" => "auto"}
    assert is_nil(page.leased_by)
  end

  test "browser LightOn output is cleaned like the local pipeline", %{item: item} do
    Volunteer.offer_item(item.id)
    route_pages("browser-lighton3-1b")
    {:ok, unit} = Volunteer.lease("alice")

    {:ok, c} =
      Volunteer.submit("alice", unit.page_id, %{
        text: "Real text\n\nNote: The image shows a hand.",
        pipeline: "browser-lighton3-1b"
      })

    assert c.text == "Real text"
    assert Repo.get!(Page, unit.page_id).text == "Real text"
  end

  test "browser layout regions are kept, unknown keys dropped; malformed regions are refused",
       %{item: item} do
    Volunteer.offer_item(item.id)
    route_pages("browser-glm")
    {:ok, unit} = Volunteer.lease("alice")

    good = [
      %{"order" => -1, "label" => "page", "bbox" => [0, 0, 1000, 1400], "model" => "browser-glm"},
      %{
        "order" => 0,
        "label" => "text",
        "bbox" => [10, 20, 500, 300],
        "score" => 0.9,
        "text" => nil,
        "tier" => 1,
        "evil" => String.duplicate("x", 10_000)
      }
    ]

    submit = fn regions ->
      Volunteer.submit("alice", unit.page_id, %{
        text: "T",
        pipeline: "browser-glm",
        regions: regions
      })
    end

    for bad <- [
          %{"label" => "text", "bbox" => [1, 2, 3]},
          %{"label" => "text", "bbox" => ["a", 2, 3, 4]},
          %{"label" => String.duplicate("l", 41), "bbox" => [1, 2, 3, 4]},
          %{"bbox" => [1, 2, 3, 4]},
          "not a region"
        ] do
      assert {:error, %Ecto.Changeset{}} = submit.(good ++ [bad])
    end

    # nothing was stored and the lease is still alice's
    assert Repo.get!(Page, unit.page_id).leased_by == "alice"

    {:ok, c} = submit.(good)
    assert [%{"label" => "page"}, %{"label" => "text", "score" => 0.9} = text] = c.regions
    refute Map.has_key?(text, "evil")
    assert Repo.get!(Page, unit.page_id).regions == c.regions
  end

  test "clean strips LightOn's invented figure descriptions from region texts too" do
    cleaned =
      Volunteer.clean(%{
        "pipeline" => "browser-lighton3-1b",
        "text" => "Hello\n\n![image](image_1.png)",
        "regions" => [
          %{"label" => "text", "bbox" => [0, 0, 5, 5], "text" => "Hello"},
          %{"label" => "image", "bbox" => [0, 5, 5, 9], "text" => "![image](image_1.png)"},
          %{"label" => "image", "bbox" => [0, 9, 5, 12], "text" => nil}
        ]
      })

    assert cleaned["text"] == "Hello"
    assert [%{"text" => "Hello"}, %{"text" => ""}, %{"text" => nil}] = cleaned["regions"]

    # other pipelines' region texts are left alone
    assert [%{"text" => "![image](image_1.png)"}] =
             Volunteer.clean(%{
               "pipeline" => "browser-glm",
               "regions" => [
                 %{"label" => "image", "bbox" => [0, 0, 1, 1], "text" => "![image](image_1.png)"}
               ]
             })["regions"]
  end

  test "clean turns Chandra's HTML into text, page and regions" do
    html = "<h1>שלום</h1><p>עולם<br/>טוב</p><del>gone</del>"

    cleaned =
      Volunteer.clean(%{
        "pipeline" => "browser-chandra2",
        "text" => html,
        "regions" => [%{"label" => "text", "bbox" => [0, 0, 5, 5], "text" => html}]
      })

    assert cleaned["text"] == "שלום\n\nעולם\nטוב"
    assert [%{"text" => "שלום\n\nעולם\nטוב"}] = cleaned["regions"]
  end

  test "clean turns browser Nemotron's raw blocks into text, as the native pipeline does" do
    raw =
      "<x_0.1><y_0.1>Τίτλος<x_0.9><y_0.2><class_Title>\n\n" <>
        "<x_0.1><y_0.3>logo<x_0.2><y_0.4><class_Picture>\n\n" <>
        "<x_0.1><y_0.5>a \\* b<x_0.9><y_0.6><class_Text>"

    cleaned = Volunteer.clean(%{"pipeline" => "browser-nemotron", "text" => raw})
    assert cleaned["text"] == GlamScribe.PageProcessor.nemotron_text(raw)
    assert cleaned["text"] == "Τίτλος\n\na * b"
    assert "browser-nemotron" in GlamScribe.Models.browser_pipelines()
  end

  test "Kraken's line-by-line text passes through as sent" do
    text = "In principio erat uerbum\n&uerbum erat apud deum"

    assert Volunteer.clean(%{"pipeline" => "browser-kraken-ppocr", "text" => text})["text"] ==
             text

    assert "browser-kraken-ppocr" in GlamScribe.Models.browser_pipelines()
  end

  test "clean cuts a model's runaway repetition to one occurrence, as the native pipeline does" do
    # Chandra looping to its token limit on an Arabic manuscript
    loop = String.duplicate("<u>دمی</u> <u>یرمی</u> <u>رمیاً</u> <u>پم</u> ", 60)
    html = "<p>واللذات</p>\n<p>" <> loop <> "</p>"

    text = Volunteer.clean(%{"pipeline" => "browser-chandra2", "text" => html})["text"]
    assert text =~ "واللذات"
    assert String.length(text) < 60

    [region] =
      Volunteer.clean(%{
        "pipeline" => "browser-lighton3-1b",
        "regions" => [%{"bbox" => [0, 0, 10, 10], "label" => "text", "text" => loop}]
      })["regions"]

    assert String.length(region["text"]) < 120

    # ordinary text is untouched
    prose = "Una línea de texto.\nOtra línea, distinta de la primera."

    assert Volunteer.clean(%{"pipeline" => "browser-lighton3-1b", "text" => prose})["text"] ==
             prose
  end

  test "clean_regions caps the count and tolerates non-lists" do
    many = for i <- 1..600, do: %{label: "text", bbox: [i, i, i + 1, i + 1]}
    assert length(Volunteer.clean_regions(many)) == 500
    assert %{"label" => "text", "bbox" => [1, 1, 2, 2]} = hd(Volunteer.clean_regions(many))
    assert Volunteer.clean_regions(nil) == []
    assert Volunteer.clean_regions(%{"bbox" => [1, 2, 3, 4]}) == []
  end

  test "only the lease holder can submit; settled pages refuse more", %{item: item} do
    Volunteer.offer_item(item.id)
    route_pages()
    {:ok, unit} = Volunteer.lease("alice")
    assert {:error, :not_leased} = Volunteer.submit("mallory", unit.page_id, result("spam"))
    {:ok, _} = Volunteer.submit("alice", unit.page_id, result("ok"))
    # nobody holds a lease on a settled page
    assert {:error, :not_leased} = Volunteer.submit("bob", unit.page_id, result("late"))
    assert {:error, :not_found} = Volunteer.submit("alice", -1, result("x"))
  end

  test "replicated pages are accepted when workers agree", %{item: item} do
    Volunteer.offer_item(item.id, 2)
    route_pages()
    {:ok, u} = Volunteer.lease("alice", item_id: item.id)
    {:ok, c1} = Volunteer.submit("alice", u.page_id, result("The quick brown fox"))
    assert c1.status == "submitted"
    assert Repo.get!(Page, u.page_id).status == "offered"

    # alice won't get the same page twice; bob does
    {:ok, ua} = Volunteer.lease("alice")
    refute ua.page_id == u.page_id
    {:ok, ub} = Volunteer.lease("bob")
    assert ub.page_id == u.page_id

    {:ok, _} = Volunteer.submit("bob", u.page_id, result("The quick brown fox"))
    page = Repo.get!(Page, u.page_id) |> Repo.preload(:contributions)
    assert page.status == "done"
    assert page.stats["contributions"] == 2
    assert Enum.all?(page.contributions, &(&1.status == "accepted"))
  end

  test "replicas that disagree mark the page disputed", %{item: item} do
    Volunteer.offer_item(item.id, 2)
    route_pages()
    {:ok, u} = Volunteer.lease("alice")
    {:ok, _} = Volunteer.submit("alice", u.page_id, result("The quick brown fox jumps"))
    {:ok, _} = Volunteer.lease("bob")
    {:ok, _} = Volunteer.submit("bob", u.page_id, result("Lorem ipsum dolor sit amet"))

    page = Repo.get!(Page, u.page_id)
    assert page.status == "disputed"
    assert Repo.get!(Item, item.id).status == "processing"
  end

  test "a rejected reading doesn't block re-reading the page", %{item: item} do
    Volunteer.offer_item(item.id)
    route_pages()
    {:ok, u} = Volunteer.lease("alice", item_id: item.id)
    {:ok, c} = Volunteer.submit("alice", u.page_id, result("garbage"))

    # an operator rejects it and re-offers the page
    c |> Ecto.Changeset.change(status: "rejected") |> Repo.update!()

    Repo.get!(Page, u.page_id)
    |> Ecto.Changeset.change(status: "offered", text: nil)
    |> Repo.update!()

    {:ok, again} = Volunteer.lease("bob", item_id: item.id)
    assert again.page_id == u.page_id
    {:ok, c2} = Volunteer.submit("bob", u.page_id, result("good text"))
    assert c2.status == "accepted"
    assert Repo.get!(Page, u.page_id).text == "good text"
  end

  test "invalid submissions are rejected without consuming the lease", %{item: item} do
    Volunteer.offer_item(item.id)
    route_pages()
    {:ok, u} = Volunteer.lease("alice")
    assert {:error, %Ecto.Changeset{}} = Volunteer.submit("alice", u.page_id, %{text: nil})
    assert Repo.get!(Page, u.page_id).leased_by == "alice"
  end

  test "tokens map to workers with constant-time comparison" do
    Application.put_env(:glam_scribe, Volunteer, tokens: %{"s3cret" => "alice"})
    on_exit(fn -> Application.delete_env(:glam_scribe, Volunteer) end)

    assert Volunteer.worker_for_token("s3cret") == {:ok, "alice"}
    assert Volunteer.worker_for_token("nope") == :error
    assert Volunteer.worker_for_token("") == :error
    assert Volunteer.worker_for_token(nil) == :error
  end

  describe "routing happens on volunteers' machines" do
    @print %{
      "scripts" => ["latin"],
      "material" => "printed",
      "layout" => "simple",
      "has_text" => true,
      "rotate" => 0
    }
    @manuscript %{@print | "material" => "manuscript_premodern"}

    defp sorter(worker, opts \\ []),
      do: Volunteer.lease(worker, [pipelines: [], tasks: ["route", "ocr"]] ++ opts)

    test "pages are sorted by volunteers, then go only to workers hosting the pick",
         %{item: item} do
      Volunteer.offer_item(item.id)

      # nothing is routed: a worker that accepts route tasks gets one
      {:ok, u} = sorter("ada")
      assert u.task == "route" and is_nil(u.route)
      assert Repo.get!(Page, u.page_id).leased_by == "ada"

      {:ok, route} = Volunteer.submit_route("ada", u.page_id, @print)
      # print: Chandra, in a browser (volunteers read in browsers only)
      assert route["pipeline"] == "browser-chandra2" and route["routed_by"] == "ada"
      page = Repo.get!(Page, u.page_id)
      assert page.status == "offered" and is_nil(page.leased_by)

      # someone hosting other models never gets it to read
      assert {:ok, %{task: "route"}} =
               Volunteer.lease("lia", pipelines: ["browser-lighton3-4b"], tasks: ["route", "ocr"])

      assert Volunteer.lease("lia", pipelines: ["browser-lighton3-4b"]) == :none

      # someone hosting Chandra does, with the route (minus who sorted it)
      {:ok, o} = Volunteer.lease("cho", pipelines: ["browser-chandra2"])
      assert o.task == "ocr" and o.page_id == u.page_id
      assert o.route["pipeline"] == "browser-chandra2"
      refute Map.has_key?(o.route, "routed_by")
    end

    test "a browser's script-model rotation stands on Hebrew pages; the page classifier's doesn't",
         %{item: item} do
      Repo.update_all(Item,
        set: [route: %{"expected_scripts" => ["hebrew"], "language" => "Hebrew"}]
      )

      Volunteer.offer_item(item.id)
      flipped = %{@print | "scripts" => ["hebrew"], "rotate" => 180}

      {:ok, u} = sorter("ada")
      {:ok, route} = Volunteer.submit_route("ada", u.page_id, flipped)
      assert route["rotate"] == 0

      {:ok, u2} = sorter("ada")
      assert u2.page_id != u.page_id

      {:ok, route} =
        Volunteer.submit_route(
          "ada",
          u2.page_id,
          Map.put(flipped, "rotate_source", "script_model")
        )

      assert route["rotate"] == 180
    end

    test "Greek pages are told apart by the catalog's title and date", %{item: item} do
      greek = %{"expected_scripts" => ["greek"], "language" => "Greek, Modern (1453-)"}

      Repo.update_all(Item,
        set: [route: greek, metadata: %{"Title" => "ο φασισμός δεν θα περάσει"}]
      )

      Volunteer.offer_item(item.id)
      el = %{@print | "scripts" => ["greek"]}

      {:ok, u} = sorter("ada")
      {:ok, route} = Volunteer.submit_route("ada", u.page_id, el)
      assert route["orthography"] == "monotonic"
      assert route["reason"] =~ "Greek print, monotonic"

      # a book catalogued with a transliterated title: its date decides
      Repo.update_all(Item,
        set: [metadata: %{"Title" => "Historika meletēmata", "Date" => "1884"}]
      )

      {:ok, u2} = sorter("ada")
      {:ok, route} = Volunteer.submit_route("ada", u2.page_id, el)
      assert route["orthography"] == "polytonic"
      assert route["reason"] =~ "polytonic or undated"
    end

    test "Chinese tables go to browsers running the 4B, Chinese TOCs (since 2026-11-29) to Chandra 2",
         %{item: item} do
      Repo.update_all(Item,
        set: [route: %{"expected_scripts" => ["han"], "language" => "Chinese"}]
      )

      Volunteer.offer_item(item.id)
      zh = %{@print | "scripts" => ["han"]}

      {:ok, u} = sorter("ada")
      {:ok, route} = Volunteer.submit_route("ada", u.page_id, Map.put(zh, "table_kind", "table"))
      assert route["pipeline"] == "browser-lighton3-4b" and route["table_kind"] == "table"
      assert route["reason"] =~ "Chinese table"

      {:ok, u2} = sorter("ada")

      {:ok, route} =
        Volunteer.submit_route("ada", u2.page_id, Map.merge(zh, %{"table_kind" => "toc"}))

      assert route["pipeline"] == "browser-chandra2" and route["table_kind"] == "toc"

      # each is offered to its model's hosts; nothing waits for Ovis
      {:ok, l} = Volunteer.lease("big", pipelines: ["browser-lighton3-4b"])
      assert l.page_id == u.page_id and l.route["read"] == %{"max_side" => 1024, "mode" => "page"}
      {:ok, l} = Volunteer.lease("big2", pipelines: ["browser-chandra2"])
      assert l.page_id == u2.page_id and l.route["read"]["max_pixels"] == 2_600_000
      assert Volunteer.lease("cli", pipelines: ["ovis"]) == :none
    end

    test "work for a model nobody hosts waits, and demand says so", %{item: item} do
      Volunteer.offer_item(item.id)
      {:ok, u} = sorter("ada")
      {:ok, _} = Volunteer.submit_route("ada", u.page_id, @manuscript)

      d = Volunteer.demand()
      assert d.to_route == 2 and d.sorters == 1
      assert [%{pipeline: "browser-chandra2", waiting: 1, hosts: 0}] = d.pipelines

      Volunteer.lease("cho", pipelines: ["browser-chandra2"], tasks: ["ocr"])
      assert [%{hosts: 1}] = Volunteer.demand().pipelines

      # presence expires after a lease period
      later = DateTime.add(DateTime.utc_now(), Volunteer.lease_seconds() + 60)
      assert [%{hosts: 0}] = Volunteer.demand(later).pipelines
    end

    test "Spanish print goes to browsers hosting LightOn 3 1B; command-line workers can't take it",
         %{item: item} do
      Repo.update_all(Item,
        set: [route: %{"expected_scripts" => ["latin"], "language" => "Spanish"}]
      )

      Volunteer.offer_item(item.id)
      {:ok, u} = sorter("ada")
      {:ok, route} = Volunteer.submit_route("ada", u.page_id, @print)
      assert route["pipeline"] == "browser-lighton3-1b"

      cli = GlamScribe.Models.hostable_pipelines(:native)
      refute "browser-lighton3-1b" in cli

      assert {:ok, %{task: "route"}} =
               Volunteer.lease("cli", pipelines: cli, tasks: ["route", "ocr"])

      {:ok, b} = Volunteer.lease("tab", pipelines: ["browser-lighton3-1b"])
      assert b.page_id == u.page_id and b.route["pipeline"] == "browser-lighton3-1b"
      # the browser is told how to read it (Spanish: whole page at 1540 px)
      assert b.route["read"] == %{"max_side" => 1540, "mode" => "page"}
    end

    test "Russian print goes to browsers at 1540 px; undated Greek print to Chandra 2",
         %{item: item} do
      for {hint, lang, pipeline, read} <- [
            {["cyrillic"], "Russian", "browser-lighton3-1b",
             %{"max_side" => 1540, "mode" => "page"}},
            # no date, so the polytonic cell (approved 2026-11-29): 2.6 MP
            {["greek"], "Greek, Modern", "browser-chandra2",
             %{
               "max_side" => 2000,
               "max_pixels" => 2_600_000,
               "max_new_tokens" => 8192,
               "mode" => "page"
             }}
          ] do
        Repo.update_all(Page, set: [route: nil, status: "pending", leased_by: nil])
        Repo.update_all(Item, set: [route: %{"expected_scripts" => hint, "language" => lang}])
        Volunteer.offer_item(item.id, 1, [0])
        {:ok, u} = sorter("ada")
        {:ok, route} = Volunteer.submit_route("ada", u.page_id, @print)
        assert route["pipeline"] == pipeline
        assert route["read"] == read

        {:ok, b} = Volunteer.lease("tab", pipelines: [pipeline])
        assert b.route["read"] == read
      end
    end

    test "a page with no text is done once sorted; nobody needs to read it", %{item: item} do
      Volunteer.offer_item(item.id, 1, [0])
      {:ok, u} = sorter("ada")
      {:ok, route} = Volunteer.submit_route("ada", u.page_id, %{@print | "has_text" => false})
      assert route["pipeline"] == "none"

      page = Repo.get!(Page, u.page_id)
      assert page.status == "done" and page.text == "" and page.pipeline == "volunteer:none"
      assert Repo.get!(Item, item.id).status == "done"
      assert Volunteer.demand().pipelines == []
    end

    test "route submissions are checked", %{item: item} do
      Volunteer.offer_item(item.id)
      {:ok, u} = sorter("ada")
      assert {:error, :not_leased} = Volunteer.submit_route("eve", u.page_id, @print)
      assert {:error, :invalid_classification} = Volunteer.submit_route("ada", u.page_id, %{})
      assert {:error, :not_found} = Volunteer.submit_route("ada", -1, @print)
      {:ok, _} = Volunteer.submit_route("ada", u.page_id, @print)
      assert {:error, :already_routed} = Volunteer.submit_route("ada", u.page_id, @print)
    end

    test "items with a fixed pipeline are never sent for routing", %{item: item} do
      Repo.update_all(Item, set: [pipeline: "chandra-page"])
      Volunteer.offer_item(item.id)
      assert sorter("ada") == :none
    end

    test "gold pages get sorted too, and are only served to hosts of their pick", %{item: item} do
      gold =
        Repo.insert!(%Page{
          item_id: item.id,
          canvas_index: 70,
          image_service: "https://iiif.example.org/g",
          status: "gold",
          gold_text: "Known"
        })

      assert {:ok, %{task: "route", page_id: id}} = sorter("ada", gold: true)
      assert id == gold.id
      {:ok, _} = Volunteer.submit_route("ada", gold.id, @print)
      assert Repo.get!(Page, gold.id).status == "gold"

      assert Volunteer.lease("lia", pipelines: ["browser-lighton3-4b"], gold: true) == :none
      {:ok, g} = Volunteer.lease("cho", pipelines: ["browser-chandra2"], gold: true)

      assert g.page_id == gold.id and g.task == "ocr" and
               g.route["pipeline"] == "browser-chandra2"
    end
  end

  describe "self-registration" do
    test "register returns a one-time token that authenticates; only its hash is stored" do
      assert {:ok, account, token} = Volunteer.register("  Ada L. ")
      assert account.name == "Ada L."
      refute account.token_hash == token
      assert account.token_hash == Volunteer.Account.hash(token)
      assert Volunteer.worker_for_token(token) == {:ok, "Ada L."}
      assert Volunteer.worker_for_token(token <> "x") == :error
    end

    test "names must be unique, sane, and not shadow configured workers" do
      Application.put_env(:glam_scribe, Volunteer, tokens: %{"s3cret" => "alice"})
      on_exit(fn -> Application.delete_env(:glam_scribe, Volunteer) end)

      {:ok, _, _} = Volunteer.register("bob")
      assert {:error, cs} = Volunteer.register("bob")
      assert "is taken" in errors_on(cs).name
      assert {:error, cs} = Volunteer.register("alice")
      assert "is taken" in errors_on(cs).name
      assert {:error, _} = Volunteer.register("x")
      assert {:error, _} = Volunteer.register("<script>")

      # configured tokens still win
      assert Volunteer.worker_for_token("s3cret") == {:ok, "alice"}
    end

    test "registration is open unless configured closed" do
      assert Volunteer.registration() == :open
    end
  end

  describe "summary and activity feed" do
    test "submissions broadcast and show up in the summary", %{item: item} do
      Volunteer.subscribe()
      Volunteer.offer_item(item.id)
      route_pages()
      {:ok, u} = Volunteer.lease("alice")
      {:ok, _} = Volunteer.submit("alice", u.page_id, result("Hello world"))

      assert_receive {:contribution, %{worker: "alice", status: "accepted", label: "Book"} = e}
      assert e.chars == 11
      assert e.image_service == "https://iiif.example.org/p0"

      s = Volunteer.summary()
      assert s.pages_done == 1
      assert s.pages_open == 2
      assert s.volunteers == 1
      assert [%{worker: "alice", pages: 1, gold_pages: 0, mean_cer: nil}] = s.leaderboard
      assert [%{worker: "alice"}] = s.recent
      assert [%{id: "item-1", done: 1, open: 2}] = s.open_items

      # readings an operator rejects drop out of the public feed
      Repo.update_all(Volunteer.Contribution, set: [status: "rejected"])
      assert Volunteer.summary().recent == []
    end

    test "gold submissions stay out of the feed but count toward accuracy", %{item: item} do
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 50,
        image_service: "https://iiif.example.org/gold",
        status: "gold",
        gold_text: "Known text"
      })

      Volunteer.subscribe()
      route_pages()
      {:ok, u} = Volunteer.lease("carol", gold: true)
      {:ok, %{status: "gold"}} = Volunteer.submit("carol", u.page_id, result("Known text"))
      # (the topic is global: other async tests may broadcast their own pages)
      gold_id = u.page_id
      refute_receive {:contribution, %{page_id: ^gold_id}}

      s = Volunteer.summary()
      assert s.recent == []
      assert [%{worker: "carol", pages: 0, gold_pages: 1, mean_cer: +0.0}] = s.leaderboard
    end
  end

  describe "hidden gold pages" do
    setup %{pages: [p0 | _]} do
      gold =
        Repo.insert!(%Page{
          item_id: "item-1",
          canvas_index: 99,
          image_service: "https://iiif.example.org/gold",
          status: "gold",
          gold_text: "The quick brown fox"
        })

      %{gold: gold, p0: p0}
    end

    test "gold leases look like normal units and score the worker", %{gold: gold, item: item} do
      Volunteer.offer_item(item.id)
      route_pages()
      {:ok, unit} = Volunteer.lease("alice", gold: true)
      assert unit.page_id == gold.id
      assert Map.keys(unit) == Map.keys(elem(Volunteer.lease("bob", gold: false), 1))

      {:ok, c} = Volunteer.submit("alice", unit.page_id, result("The quick brown fax"))
      assert c.status == "gold"
      assert_in_delta c.agreement_cer, 1 / 19, 0.01

      # the gold page itself is untouched
      g = Repo.get!(Page, gold.id)
      assert g.status == "gold" and is_nil(g.text) and is_nil(g.leased_by)

      assert %{"alice" => %{gold_pages: 1, mean_cer: cer}} = Volunteer.worker_stats()
      assert_in_delta cer, 1 / 19, 0.01

      # each worker sees a gold page at most once; then real work
      {:ok, next} = Volunteer.lease("alice", gold: true)
      refute next.page_id == gold.id
    end

    test "a gold submission without text is refused and scores nothing", %{gold: gold} do
      route_pages("lighton4b")
      {:ok, %{page_id: id}} = Volunteer.lease("alice", gold: true)
      assert id == gold.id

      assert {:error, %Ecto.Changeset{errors: [text: _]}} =
               Volunteer.submit("alice", id, %{"pipeline" => "lighton4b"})

      assert Volunteer.worker_stats() == %{}
      assert Repo.get!(Page, gold.id).leased_by == "alice"
    end

    test "pages in normal volunteer work are never handed out as gold", %{gold: gold} do
      Repo.update_all(Page, set: [status: "offered"])
      {:ok, unit} = Volunteer.lease("alice", gold: true)
      refute unit.page_id == gold.id
    end

    test "gold_rate 0 never serves gold", %{item: item, gold: gold} do
      Volunteer.offer_item(item.id)
      ids = for w <- ~w(a b c), do: elem(Volunteer.lease(w), 1).page_id
      refute gold.id in ids
    end

    test "import_gold/0 imports the checked-in eval set" do
      gold_pages = fn ->
        Repo.aggregate(from(p in Page, where: not is_nil(p.gold_text)), :count)
      end

      before = gold_pages.()
      n = Volunteer.import_gold()
      assert n > 0
      assert gold_pages.() == before + n
    end

    test "import_gold creates hidden items and reuses library pages" do
      eval_pages = [
        %{
          id: "en_print__new_000",
          category: "en_print",
          manifest_id: "4828355f-0000-4000-8000-000000000000",
          canvas_index: 3,
          image_service: "https://iiif.example.org/x",
          ground_truth: "Gold text",
          canvas_id: "c3",
          width: 10,
          height: 20
        },
        %{
          id: "en_print__item-1_000",
          category: "en_print",
          manifest_id: "item-1",
          canvas_index: 0,
          image_service: "ignored",
          ground_truth: "Library page truth"
        },
        %{id: "x", category: "en", manifest_id: "z", canvas_index: 0, ground_truth: nil}
      ]

      assert Volunteer.import_gold(eval_pages) == 2

      hidden = Repo.get!(Item, "4828355f-0000-4000-8000-000000000000")
      assert hidden.status == "gold"

      # submissions refresh item status; that must not un-hide a gold holder
      GlamScribe.Library.refresh_item_status(hidden.id)
      assert Repo.get!(Item, hidden.id).status == "gold"
      assert hidden.route["expected_scripts"] == ["latin"]
      assert hidden.route["language"] == "English"

      browse = GlamScribe.Library.Browse
      ids = Enum.map(browse.list(browse.parse(%{})).entries, & &1.id)
      refute "4828355f-0000-4000-8000-000000000000" in ids

      reused = Repo.get_by!(Page, item_id: "item-1", canvas_index: 0)
      assert reused.gold_text == "Library page truth"
      assert reused.image_service == "https://iiif.example.org/p0"
    end
  end

  describe "command-line (admin-issued) tokens" do
    test "issue_cli_token makes a one-time token that may lease non-browser work" do
      assert {:ok, account, token} = Volunteer.issue_cli_token("lab-mac", "admin@example.com")
      assert account.admin_issued and account.issued_by == "admin@example.com"
      assert account.token_hash == Volunteer.Account.hash(token)
      assert Volunteer.authenticate(token) == {:ok, %{name: "lab-mac", cli?: true}}
      assert Volunteer.worker_for_token(token) == {:ok, "lab-mac"}
      assert [%{name: "lab-mac"}] = Volunteer.list_cli_accounts()
    end

    test "self-registered tokens are browser-only; bad tokens fail" do
      {:ok, _, token} = Volunteer.register("Browser Bea")
      assert Volunteer.authenticate(token) == {:ok, %{name: "Browser Bea", cli?: false}}
      assert Volunteer.list_cli_accounts() == []
      assert Volunteer.authenticate("nope") == :error
      assert Volunteer.authenticate("") == :error
      assert Volunteer.authenticate(nil) == :error
    end

    test "names are shared with self-registered accounts" do
      {:ok, _, _} = Volunteer.register("taken")
      assert {:error, cs} = Volunteer.issue_cli_token("taken", "admin@example.com")
      assert "is taken" in errors_on(cs).name
    end

    test "revoking deletes only admin-issued accounts" do
      {:ok, cli, token} = Volunteer.issue_cli_token("lab", "admin@example.com")
      {:ok, browser, _} = Volunteer.register("tab")
      assert {:error, :not_found} = Volunteer.revoke_cli_token(browser.id)
      assert {:ok, _} = Volunteer.revoke_cli_token(cli.id)
      assert Volunteer.authenticate(token) == :error
      assert {:error, :not_found} = Volunteer.revoke_cli_token(cli.id)
    end

    test "browser_only leases never hand out non-browser pipelines' pages", %{item: item} do
      Volunteer.offer_item(item.id)
      Repo.update_all(Page, set: [route: %{"pipeline" => "chandra-page"}])

      # a browser token claiming to host a command-line pipeline gets nothing
      assert Volunteer.lease("tab", pipelines: ["chandra-page"], browser_only: true) == :none
      assert Volunteer.lease("tab", pipelines: nil, browser_only: true) == :none
      # and isn't counted as hosting it
      assert [%{pipeline: "chandra-page", hosts: 0}] = Volunteer.demand().pipelines

      assert {:ok, %{route: %{"pipeline" => "chandra-page"}}} =
               Volunteer.lease("cli", pipelines: ["chandra-page"], browser_only: false)

      # browser pipelines still go to browser tokens
      Repo.update_all(Page, set: [route: %{"pipeline" => "browser-lighton3-1b"}])

      assert {:ok, %{route: %{"pipeline" => "browser-lighton3-1b"}}} =
               Volunteer.lease("tab2", pipelines: ["browser-lighton3-1b"], browser_only: true)
    end

    test "public_demand keeps browser rows and counts the rest without names", %{item: item} do
      Volunteer.offer_item(item.id)
      [p0 | rest] = Repo.all(from p in Page, order_by: p.canvas_index)

      Repo.update_all(from(p in Page, where: p.id == ^p0.id),
        set: [route: %{"pipeline" => "browser-lighton3-1b"}]
      )

      ids = Enum.map(rest, & &1.id)

      Repo.update_all(from(p in Page, where: p.id in ^ids),
        set: [route: %{"pipeline" => "ovis"}]
      )

      demand = Volunteer.public_demand(Volunteer.demand())
      assert [%{pipeline: "browser-lighton3-1b", waiting: 1}] = demand.pipelines
      assert demand.non_browser_waiting == 2
    end
  end
end
