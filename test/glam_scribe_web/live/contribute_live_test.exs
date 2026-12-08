defmodule GlamScribeWeb.ContributeLiveTest do
  # mutates :glam_scribe app env (registration mode)
  use GlamScribeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  setup do
    Application.put_env(:glam_scribe, Volunteer, registration: :open)
    on_exit(fn -> Application.delete_env(:glam_scribe, Volunteer) end)

    item =
      Repo.insert!(%Item{
        id: "item-c",
        label: "Pamphlet",
        manifest_url: "https://example.org/m.json",
        route: %{"expected_scripts" => ["latin"]}
      })

    for i <- 0..1 do
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: i,
        image_service: "https://iiif.test/p#{i}"
      })
    end

    Volunteer.offer_item(item.id)
    %{item: item}
  end

  test "shows totals, open items and an empty feed", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/contribute")
    assert has_element?(view, "#stat-open", "2")
    assert has_element?(view, "#queue-route", "2")
    assert has_element?(view, "#demand-route", "2")
    assert has_element?(view, "#stat-done", "0")
    assert has_element?(view, "#open-item-c", "Pamphlet")
    assert has_element?(view, "#open-item-c a[href='/items/item-c/pages.jsonl']")
    assert has_element?(view, "#join-form")
    assert has_element?(view, "#activity #no-activity")
    refute has_element?(view, "#activity li[id^='activity-']")
  end

  test "the dataset lists only a few open items, nearest finished first", %{conn: conn} do
    for n <- 1..8 do
      Repo.insert!(%Item{id: "more-#{n}", label: "More #{n}", manifest_url: "https://e/#{n}"})

      for i <- 0..3 do
        Repo.insert!(%Page{
          item_id: "more-#{n}",
          canvas_index: i,
          status: if(i < rem(n, 4), do: "done", else: "offered")
        })
      end
    end

    {:ok, view, _} = live(conn, ~p"/contribute")

    assert view
           |> element("#open-items")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("li")
           |> Enum.count() == 6

    # 3 of 4 done comes first
    assert has_element?(view, "#open-items li:first-child#open-more-3")
    assert has_element?(view, "#open-items-more", "3 more")
    assert has_element?(view, "#dataset-downloads[href='/data']")
  end

  test "the page is cross-origin isolated (multi-threaded WASM for the worker)", %{conn: conn} do
    conn = get(conn, ~p"/contribute")
    assert get_resp_header(conn, "cross-origin-opener-policy") == ["same-origin"]
    assert get_resp_header(conn, "cross-origin-embedder-policy") == ["credentialless"]

    # other pages aren't
    assert get_resp_header(get(build_conn(), ~p"/"), "cross-origin-embedder-policy") == []
  end

  test "joining creates an account, shows the token once and stores it client-side", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/contribute")

    view |> form("#join-form", join: %{name: "Grace"}) |> render_submit()

    assert has_element?(view, "#me", "Grace")

    token =
      view
      |> element("#new-token code")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()

    assert Volunteer.worker_for_token(token) == {:ok, "Grace"}
    assert_push_event(view, "store_token", %{token: ^token})

    view |> element("#dismiss-token") |> render_click()
    refute has_element?(view, "#new-token")
  end

  test "taken names show an error", %{conn: conn} do
    {:ok, _, _} = Volunteer.register("Grace")
    {:ok, view, _} = live(conn, ~p"/contribute")
    html = view |> form("#join-form", join: %{name: "Grace"}) |> render_submit()
    assert html =~ "That name is taken."
    refute has_element?(view, "#me")
  end

  test "a saved token restores the session; a bad one is forgotten", %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Hopper")
    {:ok, view, _} = live(conn, ~p"/contribute")

    render_hook(view, "restore", %{"token" => "nope"})
    assert_push_event(view, "forget_token", %{})
    refute has_element?(view, "#me")

    render_hook(view, "restore", %{"token" => token})
    assert has_element?(view, "#me", "Hopper")
    refute has_element?(view, "#new-token")
  end

  test "start/stop drive the browser worker and results update the session", %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Lovelace")
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token})
    render_hook(view, "capabilities", %{"webgpu" => true})

    # LightOnOCR-3 1B is offered; the retired LightOnOCR-2 1B isn't
    refute has_element?(view, "#run-form input[value='onnx-community/LightOnOCR-2-1B-ONNX']")
    refute has_element?(view, "#run-form input[value='onnx-community/GLM-OCR-ONNX']")

    assert has_element?(
             view,
             "#run-form input[value='tpendragon/LightOnOCR-3-1B-ONNX'][checked]"
           )

    # the 4B (~12 GB) is offered but only runs if the volunteer ticks it
    assert has_element?(view, "#run-form input[value='tpendragon/LightOnOCR-3-4B-ONNX']")
    refute has_element?(view, "#run-form input[value='tpendragon/LightOnOCR-3-4B-ONNX'][checked]")

    # so is Chandra 2 for Hebrew print (~15 GB)
    assert has_element?(view, "#run-form input[value='tpendragon/chandra-ocr-2-ONNX']")
    refute has_element?(view, "#run-form input[value='tpendragon/chandra-ocr-2-ONNX'][checked]")
    assert has_element?(view, "#run-form input[value='tpendragon/Nemotron-3.5-Parse-ONNX']")
    assert has_element?(view, "#run-form input[value='tpendragon/kraken-ppocrv6-medium-ONNX']")

    view
    |> form("#run-form", run: %{models: ["tpendragon/LightOnOCR-3-1B-ONNX"]})
    |> render_submit()

    assert_push_event(view, "start", %{
      token: ^token,
      models: ["tpendragon/LightOnOCR-3-1B-ONNX"]
    })

    assert has_element?(view, "#stop")

    # the worker reports which model it decided to host (by demand)
    render_hook(view, "worker", %{
      "type" => "hosting",
      "model" => "tpendragon/LightOnOCR-3-1B-ONNX"
    })

    assert has_element?(view, "#hosting")

    render_hook(view, "worker", %{"type" => "log", "msg" => "model ready in 3.0 s"})
    assert has_element?(view, "#status", "model ready")

    render_hook(view, "worker", %{
      "type" => "result",
      "status" => 201,
      "text" => "Hello from a page",
      "image_url" => "https://iiif.test/p0/full/!1600,1600/0/default.jpg",
      "seconds" => 12.5
    })

    assert has_element?(view, "#session-pages", "1")

    render_hook(view, "worker", %{"type" => "routed", "status" => 201})
    assert has_element?(view, "#session-sorted", "1")
    assert has_element?(view, "#last-page", "Hello from a page")

    view |> element("#stop") |> render_click()
    assert_push_event(view, "stop", %{})
    assert has_element?(view, "#start")
  end

  test "a terminal command to copy follows the ticked boxes and hides the token on screen",
       %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Ritchie")
    {:ok, view, _} = live(conn, ~p"/contribute")
    refute has_element?(view, "#cli-command")

    render_hook(view, "restore", %{"token" => token})
    render_hook(view, "capabilities", %{"webgpu" => true})
    assert has_element?(view, "#cli-command")

    copied = fn ->
      view
      |> element("#copy-cli-command")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-command")
      |> hd()
    end

    assert copied.() =~ "--token=#{token} --models lighton-1b"
    assert copied.() =~ "/volunteer/cli.sh | sh -s --"
    refute view |> element("#cli-command-text") |> render() =~ token
    assert has_element?(view, "#cli-command-text", "--token=••••••••")

    view
    |> form("#run-form",
      run: %{
        models: ["tpendragon/kraken-ppocrv6-medium-ONNX", "tpendragon/LightOnOCR-3-1B-ONNX"]
      }
    )
    |> render_change()

    assert copied.() =~ "--models lighton-1b,kraken"

    # nothing ticked: the terminal only sorts pages, as the tab would
    render_change(view, "pick", %{})
    assert copied.() =~ "--models none"

    # phones don't get it (nor the run form)
    render_hook(view, "capabilities", %{"webgpu" => true, "mobile" => true})
    refute has_element?(view, "#cli-command")
  end

  test "a volunteer who was running rejoins the queue after a reload or reconnect",
       %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Noether")
    m = "tpendragon/LightOnOCR-3-1B-ONNX"

    # a reload (a deploy's new assets): the worker is gone, so start a new one
    {:ok, view, _} = live(conn, ~p"/contribute")

    render_hook(view, "restore", %{
      "token" => token,
      "resume" => %{"models" => [m, "evil/model"], "institutions" => ["princeton.edu"]}
    })

    assert_push_event(view, "start", %{
      token: ^token,
      models: [^m],
      institutions: ["princeton.edu"]
    })

    assert has_element?(view, "#stop")

    # a reconnect (the server restarted under a live page): the browser's
    # worker is still running, so the new server process only learns that
    {:ok, view, _} = live(conn, ~p"/contribute")

    render_hook(view, "restore", %{
      "token" => token,
      "resume" => %{"models" => [m], "institutions" => [], "alive" => true}
    })

    refute_push_event(view, "start", _)
    assert has_element?(view, "#stop")
    assert render(view) =~ "Reconnected; still running."

    # a mangled resume still rejoins (with nothing chosen it only sorts)
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token, "resume" => %{"models" => "x"}})
    assert_push_event(view, "start", %{models: []})

    # no resume: signed in, not running; a bad token runs nothing
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token, "resume" => "yes"})
    refute_push_event(view, "start", _)
    assert has_element?(view, "#start")

    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => "nope", "resume" => %{"models" => [m]}})
    refute_push_event(view, "start", _)
    refute has_element?(view, "#stop")
  end

  test "unknown models are dropped; with none allowed the browser only sorts", %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Turing")
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token})
    render_submit(view, "start", %{"run" => %{"models" => ["evil/model"]}})
    assert_push_event(view, "start", %{models: []})
  end

  @tag :admin
  test "admins see which models nobody is running", %{conn: conn} do
    GlamScribe.Repo.update_all(Page, set: [route: %{"pipeline" => "browser-kraken-ppocr"}])
    {:ok, view, _} = live(conn, ~p"/contribute")
    assert has_element?(view, "#demand-browser-kraken-ppocr", "Nobody running it")
    assert has_element?(view, "#queue-orphaned", "2")

    Volunteer.lease("lab", pipelines: ["browser-kraken-ppocr"], tasks: ["ocr"])
    {:ok, view, _} = live(conn, ~p"/contribute")
    refute has_element?(view, "#demand-browser-kraken-ppocr", "Nobody running it")
  end

  @tag :admin
  test "admins see the browser models' work with the router's reasons, and no command-line worker",
       %{conn: conn} do
    [p0, p1] = Repo.all(Page)

    Repo.update_all(from(p in Page, where: p.id == ^p0.id),
      set: [
        route: %{
          "pipeline" => "browser-lighton3-4b",
          "reason" => "Chinese table (LightOn 3 4B in a browser)"
        }
      ]
    )

    Repo.update_all(from(p in Page, where: p.id == ^p1.id),
      set: [route: %{"pipeline" => "ovis", "reason" => "Chinese table of contents"}]
    )

    {:ok, view, _} = live(conn, ~p"/contribute")
    assert has_element?(view, "#demand-browser #demand-browser-lighton3-4b", "Chinese table")
    # (a page routed to a native model before volunteers read only in browsers)
    refute has_element?(view, "#demand-ovis")
    refute has_element?(view, "#demand-cli")
    refute has_element?(view, "#cli-instructions")
    refute render(view) =~ "command-line worker"
  end

  describe "the public" do
    setup do
      [p0, p1] = Repo.all(from p in Page, order_by: p.id)

      Repo.update_all(from(p in Page, where: p.id == ^p0.id),
        set: [route: %{"pipeline" => "browser-lighton3-4b", "reason" => "Chinese table"}]
      )

      Repo.update_all(from(p in Page, where: p.id == ^p1.id),
        set: [route: %{"pipeline" => "ovis", "reason" => "Chinese table of contents"}]
      )

      :ok
    end

    test "sees browser models only", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/contribute")
      assert has_element?(view, "#demand-browser #demand-browser-lighton3-4b")
      refute has_element?(view, "#demand-cli")
      refute has_element?(view, "#demand-ovis")
      refute has_element?(view, "#demand-non-browser")
      refute has_element?(view, "#queue-non-browser")
      refute render(view) =~ "ovis"
      refute render(view) =~ "command-line"
      refute has_element?(view, "#cli-instructions")
    end

    test "isn't pointed at the command-line worker", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/contribute")
      view |> form("#join-form", join: %{name: "Ada"}) |> render_submit()
      assert has_element?(view, "#new-token")
      refute has_element?(view, "#new-token", "command-line")

      render_hook(view, "capabilities", %{"webgpu" => false})
      assert has_element?(view, "#no-webgpu")
      refute has_element?(view, "#no-webgpu", "command-line")
    end

    test "sees readings by non-browser models without their names", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/contribute")
      {:ok, u} = Volunteer.lease("lab", pipelines: ["ovis"])
      {:ok, c} = Volunteer.submit("lab", u.page_id, %{text: "Read it", pipeline: "ovis"})
      assert has_element?(view, "#activity-#{c.id}", "another model")
      refute has_element?(view, "#activity-#{c.id}", "ovis")
    end
  end

  @tag :admin
  test "admins see non-browser model names in the feed, and no command-line hints", %{
    conn: conn
  } do
    Repo.update_all(Page, set: [route: %{"pipeline" => "ovis"}])
    {:ok, view, _} = live(conn, ~p"/contribute")
    {:ok, u} = Volunteer.lease("lab", pipelines: ["ovis"])
    {:ok, c} = Volunteer.submit("lab", u.page_id, %{text: "Read it", pipeline: "ovis"})
    assert has_element?(view, "#activity-#{c.id}", "OvisOCR3")

    {:ok, _, token} = Volunteer.register("Emmy")
    render_hook(view, "restore", %{"token" => token})
    render_hook(view, "capabilities", %{"webgpu" => false})
    assert has_element?(view, "#no-webgpu")
    refute has_element?(view, "#no-webgpu", "command-line")
  end

  test "browsers without WebGPU get a fallback message", %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Noether")
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token})
    render_hook(view, "capabilities", %{"webgpu" => false})
    assert has_element?(view, "#no-webgpu")
    refute has_element?(view, "#run-form")
    # deployments that don't serve the worker: GlamScribeWeb.VolunteerStaticTest
  end

  test "phones are asked to use a computer (the models outgrow a phone tab), but may try",
       %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Lovelace")
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token})

    render_hook(view, "capabilities", %{"webgpu" => true, "mobile" => true})
    assert has_element?(view, "#phone-notice", "laptop or desktop")
    refute has_element?(view, "#run-form")

    view |> element("#phone-anyway") |> render_click()
    refute has_element?(view, "#phone-notice")
    assert has_element?(view, "#run-form")
  end

  test "desktops (and older clients that don't say) get the run form", %{conn: conn} do
    {:ok, _, token} = Volunteer.register("Hopper")
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token})

    for caps <- [%{"webgpu" => true, "mobile" => false}, %{"webgpu" => true}] do
      render_hook(view, "capabilities", caps)
      refute has_element?(view, "#phone-notice")
      assert has_element?(view, "#run-form")
    end
  end

  test "contributions from anyone appear live", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/contribute")

    GlamScribe.Repo.update_all(GlamScribe.Library.Page,
      set: [route: %{"pipeline" => "browser-glm"}]
    )

    {:ok, u} = Volunteer.lease("someone")
    {:ok, c} = Volunteer.submit("someone", u.page_id, %{text: "Read it", pipeline: "browser-glm"})

    assert has_element?(view, "#activity-#{c.id}", "someone")
    assert has_element?(view, "#activity-#{c.id}", "GLM-OCR in the browser")
    assert has_element?(view, "#stat-done", "1")
    assert has_element?(view, "#lb-someone")

    # the page number opens that page in the viewer (a URL to share)
    page = Repo.get!(Page, u.page_id)
    n = page.canvas_index + 1
    link = element(view, "#activity-#{c.id}-page", "p. #{n}")
    assert {:error, {:live_redirect, %{to: to}}} = render_click(link)
    assert to == "/items/item-c?page=#{n}"
    {:ok, item_view, _} = live(conn, to)
    assert has_element?(item_view, "#page-jump-input[value='#{n}']")
  end

  describe "the feed and leaderboard" do
    setup %{item: item} do
      [p0, p1] = Repo.all(from p in Page, where: p.item_id == ^item.id, order_by: p.canvas_index)
      Repo.update!(Ecto.Changeset.change(p1, image_service: nil))
      now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

      contributions =
        for {pipeline, status, secs_ago, page} <- [
              {"browser-lighton1b", "accepted", 5, p0},
              {"browser-lighton3-1b", "disputed", 120, p1},
              {"browser-lighton3-4b", "submitted", 2 * 3600, p0},
              {"browser-chandra2", "submitted", 3 * 86_400, p0},
              {"browser-nemotron", "submitted", 10, p0},
              {"browser-kraken-ppocr", "submitted", 10, p0},
              {nil, "submitted", 10, p0}
            ] do
          at = NaiveDateTime.add(now, -secs_ago)

          Repo.insert!(%GlamScribe.Volunteer.Contribution{
            page_id: page.id,
            worker: "w-#{pipeline || "none"}",
            pipeline: pipeline,
            text: "abc",
            status: status,
            inserted_at: at,
            updated_at: at
          })
        end

      Repo.insert!(%GlamScribe.Volunteer.Contribution{
        page_id: p0.id,
        worker: "goldie",
        text: "gold",
        status: "gold",
        agreement_cer: 0.1
      })

      # an item whose volunteer pages are all settled one way or another
      other =
        Repo.insert!(%Item{id: "item-settled", label: "Settled", manifest_url: "https://e/m"})

      Repo.insert!(%Page{
        item_id: other.id,
        canvas_index: 0,
        status: "disputed",
        pipeline: "volunteer:browser-glm"
      })

      %{contributions: contributions}
    end

    test "names models, says when, and badges the status", %{conn: conn, contributions: cs} do
      {:ok, view, _} = live(conn, ~p"/contribute")
      [lighton1b, lighton3, lighton4b, chandra, nemotron, kraken, unknown] = cs

      assert has_element?(view, "#activity-#{lighton1b.id}", "LightOnOCR 1B in the browser")
      assert has_element?(view, "#activity-#{lighton1b.id}", "just now")
      assert has_element?(view, "#activity-#{lighton3.id}", "LightOnOCR-3 1B in the browser")
      assert has_element?(view, "#activity-#{lighton3.id}", "2 min ago")
      assert has_element?(view, "#activity-#{lighton3.id} span.bg-rose-50", "Disputed")
      assert has_element?(view, "#activity-#{lighton3.id} img:not([src])")
      assert has_element?(view, "#activity-#{lighton4b.id}", "LightOnOCR-3 4B in the browser")
      assert has_element?(view, "#activity-#{lighton4b.id}", "2 h ago")

      assert has_element?(
               view,
               "#activity-#{lighton4b.id} span.bg-stone-100",
               "Waiting for a second volunteer"
             )

      assert has_element?(view, "#activity-#{chandra.id}", "Chandra OCR 2 in the browser")
      assert has_element?(view, "#activity-#{chandra.id}", "3 d ago")

      assert has_element?(
               view,
               "#activity-#{nemotron.id}",
               "NVIDIA Nemotron 3.5 Parse in the browser"
             )

      assert has_element?(
               view,
               "#activity-#{kraken.id}",
               "Kraken with PP-OCRv6 medium in the browser"
             )

      assert has_element?(view, "#activity-#{unknown.id}", "unknown model")

      assert has_element?(view, "#lb-goldie", "90%")
      # nothing left to read: not listed
      refute has_element?(view, "#open-item-settled")
    end
  end

  test "typing a name, signing out, and worker errors", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/contribute")
    view |> form("#join-form", join: %{name: "Ad"}) |> render_change()
    assert has_element?(view, "#join-form input[value='Ad']")

    {:ok, _, token} = Volunteer.register("Ada")
    render_hook(view, "restore", %{"token" => token})
    assert has_element?(view, "#me", "Ada")

    render_hook(view, "worker", %{"type" => "error", "msg" => "out of memory"})
    assert render(view) =~ "Stopped: out of memory"
    # unknown worker messages are ignored
    render_hook(view, "worker", %{"type" => "mystery"})

    view |> element("#forget") |> render_click()
    refute has_element?(view, "#me")
    assert_push_event(view, "forget_token", %{})
  end

  test "closed registration hides the join form", %{conn: conn} do
    Application.put_env(:glam_scribe, Volunteer, registration: :closed)
    {:ok, view, _} = live(conn, ~p"/contribute")
    refute has_element?(view, "#join-form")
    assert has_element?(view, "#invite-only")
    assert has_element?(view, "#token-form")
  end
end
