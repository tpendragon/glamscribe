defmodule GlamScribeWeb.VolunteerApiTest do
  # mutates :glam_scribe app env (tokens)
  use GlamScribeWeb.ConnCase, async: false

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Client
  import Ecto.Query

  setup do
    Application.put_env(:glam_scribe, Volunteer, tokens: %{"tok-alice" => "alice"})
    on_exit(fn -> Application.delete_env(:glam_scribe, Volunteer) end)

    item =
      Repo.insert!(%Item{
        id: "item-api",
        label: "Book",
        manifest_url: "https://example.org/m.json",
        pipeline: "auto",
        route: %{"expected_scripts" => ["latin"]}
      })

    for i <- 0..1 do
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: i,
        canvas_id: "c#{i}",
        image_service: "https://iiif.example.org/p#{i}",
        width: 100,
        height: 200
      })
    end

    Volunteer.offer_item(item.id)
    # already sorted by a volunteer: the picker chose GLM (GGUF)
    Repo.update_all(Page, set: [route: %{"pipeline" => "glm-gguf", "rotate" => 0}])
    %{item: item}
  end

  @hosts %{"pipelines" => ["glm-gguf"]}

  defp authed(conn, token \\ "tok-alice"),
    do: put_req_header(conn, "authorization", "Bearer " <> token)

  test "routing an unknown page is a 404" do
    for id <- ["abc", "999999999"] do
      resp =
        build_conn()
        |> authed()
        |> post(~p"/api/v1/leases/#{id}", %{"task" => "route", "classification" => "x"})

      assert json_response(resp, 404)["error"] == "not_found"
    end
  end

  test "rejects missing or bad tokens", %{conn: conn} do
    assert conn |> post(~p"/api/v1/leases") |> json_response(401)
    assert build_conn() |> authed("wrong") |> post(~p"/api/v1/leases") |> json_response(401)
  end

  test "lease, submit, then the page appears in the public dataset", %{conn: conn, item: item} do
    unit = conn |> authed() |> post(~p"/api/v1/leases", @hosts) |> json_response(200)
    assert unit["image_service"] == "https://iiif.example.org/p0"
    assert unit["expected_scripts"] == ["latin"]

    body = %{
      "text" => "Page zero",
      "regions" => [
        %{"bbox" => [0, 0, 10, 10], "label" => "text", "order" => 0, "text" => "Page zero"}
      ],
      # the leased route's pipeline
      "pipeline" => "glm-gguf",
      "provenance" => %{"models" => [%{"name" => "glm-ocr-gguf"}]}
    }

    resp = build_conn() |> authed() |> post(~p"/api/v1/leases/#{unit["page_id"]}", body)
    assert %{"status" => "accepted"} = json_response(resp, 201)

    # resubmitting a settled page conflicts
    again = build_conn() |> authed() |> post(~p"/api/v1/leases/#{unit["page_id"]}", body)
    assert json_response(again, 409)

    data = build_conn() |> get(~p"/items/#{item.id}/pages.jsonl") |> response(200)
    [record] = data |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert record["schema"] == "glam_scribe.page/2"
    assert record["canvas_id"] == GlamScribeWeb.DataLinks.iiif_base(item.id) <> "/canvas/0"
    assert record["text"] == "Page zero"
    assert record["provenance"]["pipeline"] == "volunteer:glm-gguf"
    assert record["provenance"]["worker_type"] == "browser"
    # the volunteer's name is not published
    refute data =~ "alice"
    assert [%{"bbox" => [0, 0, 10, 10]}] = record["regions"]
  end

  @tag :capture_log
  test "a degenerate reading (\"!\") is a 422 and the page goes back to the queue",
       %{conn: conn} do
    unit = conn |> authed() |> post(~p"/api/v1/leases", @hosts) |> json_response(200)
    body = %{"text" => "!", "pipeline" => "glm-gguf"}
    resp = build_conn() |> authed() |> post(~p"/api/v1/leases/#{unit["page_id"]}", body)
    assert %{"error" => "degenerate_reading", "id" => id} = json_response(resp, 422)
    assert Repo.get!(Volunteer.Contribution, id).status == "rejected"

    page = Repo.get!(Page, unit["page_id"])
    assert page.status == "offered" and is_nil(page.leased_by)
  end

  test "invalid result is 422, unknown page 404", %{conn: conn} do
    unit = conn |> authed() |> post(~p"/api/v1/leases", @hosts) |> json_response(200)
    bad = build_conn() |> authed() |> post(~p"/api/v1/leases/#{unit["page_id"]}", %{"text" => ""})
    assert json_response(bad, 422)

    assert build_conn()
           |> authed()
           |> post(~p"/api/v1/leases/999999", %{"text" => "x"})
           |> json_response(404)

    assert build_conn()
           |> authed()
           |> post(~p"/api/v1/leases/abc", %{"text" => "x"})
           |> json_response(404)
  end

  test "self-registered tokens work, and gold pages answer like normal ones" do
    {:ok, _, token} = Volunteer.register("dora")

    Repo.insert!(%Page{
      item_id: "item-api",
      canvas_index: 9,
      image_service: "https://iiif.example.org/gold",
      status: "gold",
      gold_text: "Known",
      route: %{"pipeline" => "browser-lighton3-1b"}
    })

    {:ok, unit} =
      Volunteer.lease("dora", gold: true, pipelines: ["browser-lighton3-1b"], browser_only: true)

    resp =
      build_conn()
      |> authed(token)
      |> post(~p"/api/v1/leases/#{unit.page_id}", %{
        "text" => "Known",
        "pipeline" => "browser-lighton3-1b"
      })

    # the worker must not be able to tell it was a test page
    assert %{"status" => "submitted"} = json_response(resp, 201)
    assert Volunteer.worker_stats()["dora"].gold_pages == 1
  end

  test "lease requests can declare the scripts the worker reads", %{conn: conn} do
    resp = conn |> authed() |> post(~p"/api/v1/leases", Map.put(@hosts, "scripts", ["hebrew"]))
    assert response(resp, 204)

    unit =
      build_conn()
      |> authed()
      |> post(~p"/api/v1/leases", Map.put(@hosts, "scripts", ["latin"]))
      |> json_response(200)

    assert unit["item_id"] == "item-api"
  end

  test "workers sort pages over HTTP; the server only applies the table", %{conn: conn} do
    Repo.update_all(Page, set: [route: nil])
    lease_body = %{"pipelines" => ["browser-chandra2"], "tasks" => ["route", "ocr"]}

    # a worker that says nothing about what it hosts gets no reading work
    assert build_conn() |> authed() |> post(~p"/api/v1/leases") |> response(204)

    unit = conn |> authed() |> post(~p"/api/v1/leases", lease_body) |> json_response(200)
    assert unit["task"] == "route" and is_nil(unit["route"])

    resp =
      build_conn()
      |> authed()
      |> post(~p"/api/v1/leases/#{unit["page_id"]}", %{
        "task" => "route",
        "classification" => %{
          "scripts" => ["latin"],
          "material" => "printed",
          "layout" => "simple",
          "has_text" => true,
          "rotate" => 0
        }
      })

    # (Chandra in a browser: volunteers read in browsers only)
    assert %{"status" => "routed", "pipeline" => "browser-chandra2"} = json_response(resp, 201)

    ocr = build_conn() |> authed() |> post(~p"/api/v1/leases", lease_body) |> json_response(200)
    assert ocr["task"] == "ocr" and ocr["page_id"] == unit["page_id"]
    assert ocr["route"]["pipeline"] == "browser-chandra2"

    demand = build_conn() |> authed() |> get(~p"/api/v1/demand") |> json_response(200)
    assert demand["to_route"] == 1
    assert demand["sorters"] == 1

    bad =
      build_conn()
      |> authed()
      |> post(~p"/api/v1/leases/#{unit["page_id"]}", %{"task" => "route", "classification" => "x"})

    assert json_response(bad, 409)["error"] == "already_routed"
  end

  test "workers can send raw model outputs and the server makes every decision", %{conn: conn} do
    Repo.update_all(Page, set: [route: nil])
    lease = %{"pipelines" => [], "tasks" => ["route"]}
    outs = Map.new(GlamScribe.RouterModel.spec()["outputs"], &{&1["name"], &1})

    pick = fn name, c ->
      Enum.map(outs[name]["classes"], &if(to_string(&1) == c, do: 0.9, else: 0.01))
    end

    page = %{
      "scripts" => pick.("scripts", "latin"),
      "material" => pick.("material", "printed"),
      "layout" => pick.("layout", "simple"),
      "has_text" => [0.97],
      "rotated_text" => [0.01],
      "orientation" => pick.("orientation", "0")
    }

    toc = %{
      "width" => 1000,
      "height" => 1400,
      "regions" => [%{"bbox" => [50, 100, 950, 1300], "label" => "toc", "score" => 0.96}]
    }

    unit = conn |> authed() |> post(~p"/api/v1/leases", lease) |> json_response(200)

    resp =
      build_conn()
      |> authed()
      |> post(~p"/api/v1/leases/#{unit["page_id"]}", %{
        "task" => "route",
        "raw" => %{"v" => 1, "page" => page, "layout" => toc}
      })

    assert %{"status" => "routed", "pipeline" => "browser-lighton3-4b"} = json_response(resp, 201)
    route = Repo.get!(Page, unit["page_id"]).route
    assert route["input"] == "raw" and route["table_kind"] == "toc"

    # malformed raw outputs are rejected before anything is stored
    unit = build_conn() |> authed() |> post(~p"/api/v1/leases", lease) |> json_response(200)

    bad =
      build_conn()
      |> authed()
      |> post(~p"/api/v1/leases/#{unit["page_id"]}", %{
        "task" => "route",
        "raw" => %{"page" => %{page | "has_text" => [7]}}
      })

    assert json_response(bad, 422)["error"] == "invalid_classification"
    assert is_nil(Repo.get!(Page, unit["page_id"]).route)

    # a printed book's page called a manuscript (its binding in shot) is
    # routed as print: the catalog check sees the model's probabilities
    Repo.update_all(Item, set: [metadata: %{"Format" => ["Book"]}])
    unit = build_conn() |> authed() |> post(~p"/api/v1/leases", lease) |> json_response(200)
    ms = %{page | "material" => pick.("material", "manuscript_premodern")}

    build_conn()
    |> authed()
    |> post(~p"/api/v1/leases/#{unit["page_id"]}", %{"task" => "route", "raw" => %{"page" => ms}})
    |> json_response(201)

    route = Repo.get!(Page, unit["page_id"]).route
    assert route["material_override"] == "catalog" and route["material"] == "printed"
    assert route["material_model"] == "manuscript_premodern"
  end

  test "the command-line client runs exactly the route a volunteer decided", %{item: item} do
    [p0, p1] = Repo.all(from p in Page, where: p.item_id == ^item.id, order_by: p.canvas_index)
    route = %{"pipeline" => "lighton4b", "rotate" => 180, "routed_by" => "x"}
    Repo.update_all(from(p in Page, where: p.id == ^p0.id), set: [route: route])
    Repo.update_all(from(p in Page, where: p.id == ^p1.id), set: [status: "done"])
    parent = self()

    opts = [
      server: "http://ocr.test",
      token: "tok-alice",
      pipelines: ["lighton4b"],
      once: true,
      idle_ms: 0,
      process_route: fn input, r ->
        send(parent, {:route, input.image_service, r})
        {:ok, %{text: "routed text", regions: [], route: r}}
      end,
      req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
    ]

    assert {:ok, 1} = Client.run(opts)

    assert_received {:route, "https://iiif.example.org/p0",
                     %{"pipeline" => "lighton4b", "rotate" => 180} = r}

    refute Map.has_key?(r, "routed_by")
    page = Repo.get!(Page, p0.id)
    assert page.text == "routed text" and page.pipeline == "volunteer:lighton4b"
  end

  test "a stored route runs in the worker's own runtime (same model, GGUF)" do
    Application.put_env(:glam_scribe, :ocr_runtime, :gguf)
    on_exit(fn -> Application.delete_env(:glam_scribe, :ocr_runtime) end)

    [p0 | rest] =
      Repo.all(from p in Page, where: p.item_id == "item-api", order_by: p.canvas_index)

    Repo.update_all(from(p in Page, where: p.id == ^p0.id),
      set: [route: %{"pipeline" => "chandra-page"}]
    )

    for p <- rest,
        do: Repo.update_all(from(x in Page, where: x.id == ^p.id), set: [status: "done"])

    parent = self()

    Client.run(
      server: "http://ocr.test",
      token: "tok-alice",
      pipelines: ["chandra-page"],
      once: true,
      idle_ms: 0,
      process_route: fn _, r ->
        send(parent, {:pipeline, r["pipeline"]})
        {:ok, %{text: "t", regions: []}}
      end,
      req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
    )

    assert_received {:pipeline, "chandra-page-gguf-q8"}
  end

  test "the command-line client sorts pages with its local picker; the reading is left to browsers",
       %{item: item} do
    Repo.update_all(Page, set: [route: nil])
    parent = self()

    print = %{
      "scripts" => ["latin"],
      "material" => "printed",
      "layout" => "simple",
      "has_text" => true,
      "rotate" => 0
    }

    opts = [
      server: "http://ocr.test",
      token: "tok-alice",
      pipelines: ["chandra-page"],
      once: true,
      idle_ms: 0,
      classify: fn input ->
        send(parent, {:classified, input.image_service})
        {:ok, Map.put(print, "probs", %{"junk" => 1})}
      end,
      process_route: fn _, r -> {:ok, %{text: "read with #{r["pipeline"]}", regions: []}} end,
      req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
    ]

    # 2 route units; volunteers read in browsers only, so its native
    # Chandra gets none of them
    assert {:ok, 2} = Client.run(opts)
    assert_received {:classified, "https://iiif.example.org/p0"}
    pages = Repo.all(from p in Page, where: p.item_id == ^item.id)
    assert Enum.all?(pages, &(&1.route["pipeline"] == "browser-chandra2" and is_nil(&1.text)))
    assert Enum.all?(pages, &(&1.route["routed_by"] == "alice"))
  end

  test "the command-line client sends the script model's rotation and the table/TOC call",
       %{item: item} do
    Repo.update_all(Page, set: [route: nil])

    opts = [
      server: "http://ocr.test",
      token: "tok-alice",
      pipelines: [],
      once: true,
      idle_ms: 0,
      classify: fn _ ->
        {:ok,
         %{
           "scripts" => ["latin"],
           "material" => "printed",
           "layout" => "simple",
           "has_text" => true,
           "rotate" => 180,
           "rotate_source" => "script_model",
           "table_kind" => "table"
         }}
      end,
      req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
    ]

    assert {:ok, 2} = Client.run(opts)

    for p <- Repo.all(from p in Page, where: p.item_id == ^item.id) do
      assert p.route["table_kind"] == "table" and p.route["layout"] == "table_or_toc"
      assert p.route["rotate"] == 180
    end
  end

  test "the command-line client sends raw model outputs by default", %{item: item} do
    Repo.update_all(Page, set: [route: nil])
    outs = Map.new(GlamScribe.RouterModel.spec()["outputs"], &{&1["name"], &1})

    pick = fn name, c ->
      Enum.map(outs[name]["classes"], &if(to_string(&1) == c, do: 0.9, else: 0.01))
    end

    raw = %{
      "v" => 1,
      "page" => %{
        "scripts" => pick.("scripts", "latin"),
        "material" => pick.("material", "typewritten"),
        "layout" => pick.("layout", "simple"),
        "has_text" => [0.97],
        "rotated_text" => [0.01],
        "orientation" => pick.("orientation", "0")
      }
    }

    opts = [
      server: "http://ocr.test",
      token: "tok-alice",
      pipelines: [],
      once: true,
      idle_ms: 0,
      raw_page: fn _ -> {:ok, raw} end,
      req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
    ]

    assert {:ok, 2} = Client.run(opts)

    for p <- Repo.all(from p in Page, where: p.item_id == ^item.id) do
      # typescript: browser Chandra 2 for volunteers (approved 2026-11-29)
      assert p.route["input"] == "raw" and p.route["pipeline"] == "browser-chandra2"
      assert p.route["material"] == "typewritten"
    end
  end

  test "the coordinator doesn't host the page models; workers download them from the Hub" do
    for path <- ~w(/models/router/labels.json /models/layout/pp_doclayout_v3.onnx),
        do: assert(build_conn() |> get(path) |> response(404))

    path = Path.join(System.tmp_dir!(), "layout_#{System.unique_integer([:positive])}.onnx")
    Application.put_env(:glam_scribe, :layout_onnx, path)

    on_exit(fn ->
      File.rm(path)
      Application.delete_env(:glam_scribe, :layout_onnx)
    end)

    rev = GlamScribe.Weights.entry("pp_doclayout_v3.onnx")["revision"]

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "huggingface.co"

      assert conn.request_path ==
               "/tpendragon/ocr-runner-page-models/resolve/#{rev}/pp_doclayout_v3.onnx"

      Plug.Conn.send_resp(conn, 200, "onnx bytes")
    end)

    opts = [
      server: "http://ocr.test",
      token: "t",
      req_options: [plug: {Req.Test, __MODULE__}, retry: false],
      # the real entry's SHA-256, for these stand-in bytes
      layout_entry:
        GlamScribe.Weights.entry("pp_doclayout_v3.onnx")
        |> Map.merge(%{
          "size" => 10,
          "sha256" => Base.encode16(:crypto.hash(:sha256, "onnx bytes"), case: :lower)
        })
    ]

    assert :ok = Client.ensure_models(opts)
    assert File.read!(path) == "onnx bytes"
    # already there: no download
    Req.Test.stub(__MODULE__, fn _ -> flunk("downloaded twice") end)
    assert :ok = Client.ensure_models(opts)
  end

  test "dataset 404s for unknown items" do
    assert build_conn() |> get(~p"/items/nope/pages.jsonl") |> json_response(404)
  end

  test "the volunteer client drains offered pages end to end (in-process endpoint)", %{item: item} do
    parent = self()

    fake_ocr = fn input, route ->
      send(parent, {:processed, input, route["pipeline"]})

      {:ok,
       %{
         text: "text for #{input.image_service}",
         regions: [
           %{bbox: [0, 0, 1, 1], label: "text", order: 0, model: "glm-ocr-gguf", text: "t"}
         ],
         elapsed_ms: 5,
         route: route,
         layout_model: "pp-doclayout-v3",
         tiers_used: %{1 => 1},
         flagged: 0
       }}
    end

    opts = [
      server: "http://ocr.test",
      token: "tok-alice",
      pipelines: ["glm-gguf"],
      once: true,
      process_route: fake_ocr,
      idle_ms: 0,
      req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
    ]

    assert {:ok, 2} = Client.run(opts)
    assert_received {:processed, %{expected_scripts: [:latin], width: 100}, "glm-gguf"}

    pages = Repo.all(from p in Page, where: p.item_id == ^item.id, order_by: p.canvas_index)
    assert Enum.all?(pages, &(&1.status == "done"))
    assert hd(pages).text == "text for https://iiif.example.org/p0"

    prov = hd(pages).stats
    assert prov["worker"] == "alice"
    assert [%{"name" => "glm-ocr-gguf", "backend" => "openai"}] = prov["models"]
    assert prov["route"]["pipeline"] == "glm-gguf"
    assert Repo.get!(Item, item.id).status == "done"
  end

  test "client reports no work and bad auth cleanly" do
    base = [
      server: "http://ocr.test",
      pipelines: ["glm-gguf"],
      once: true,
      idle_ms: 0,
      req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
    ]

    assert {:error, {:lease, 401, _}} = Client.run(Keyword.put(base, :token, "bad"))

    Repo.update_all(Page, set: [status: "done"])
    assert {:ok, 0} = Client.run(Keyword.put(base, :token, "tok-alice"))
  end

  test "mix task argument parsing" do
    assert Mix.Tasks.Ocr.Volunteer.parse_args(~w(--server http://x --token t --max 3 --once))[
             :max_pages
           ] == 3

    assert_raise Mix.Error, fn ->
      Mix.Tasks.Ocr.Volunteer.parse_args(~w(--server http://x --bogus))
    end
  end

  describe "browser-only vs command-line tokens" do
    test "a self-registered token gets no pages for non-browser pipelines", %{conn: conn} do
      {:ok, _, token} = Volunteer.register("tabby")
      assert conn |> authed(token) |> post(~p"/api/v1/leases", @hosts) |> response(204)

      # the demand it sees names no non-browser pipeline
      demand = build_conn() |> authed(token) |> get(~p"/api/v1/demand") |> json_response(200)
      assert demand["pipelines"] == []
      assert demand["non_browser_waiting"] == 2
    end

    test "an admin-issued token leases them", %{conn: conn} do
      {:ok, _, token} = Volunteer.issue_cli_token("lab", "admin@example.com")
      unit = conn |> authed(token) |> post(~p"/api/v1/leases", @hosts) |> json_response(200)
      assert unit["route"]["pipeline"] == "glm-gguf"

      demand = build_conn() |> authed(token) |> get(~p"/api/v1/demand") |> json_response(200)
      assert [%{"pipeline" => "glm-gguf"}] = demand["pipelines"]
      refute Map.has_key?(demand, "non_browser_waiting")
    end

    test "operator-configured tokens count as command-line tokens", %{conn: conn} do
      assert conn |> authed() |> post(~p"/api/v1/leases", @hosts) |> json_response(200)
    end

    test "a self-registered token still gets browser pipelines' pages", %{conn: conn} do
      Repo.update_all(Page, set: [route: %{"pipeline" => "browser-lighton3-1b"}])
      {:ok, _, token} = Volunteer.register("tabby")

      unit =
        conn
        |> authed(token)
        |> post(~p"/api/v1/leases", %{"pipelines" => ["browser-lighton3-1b"]})
        |> json_response(200)

      assert unit["route"]["pipeline"] == "browser-lighton3-1b"
    end
  end
end
