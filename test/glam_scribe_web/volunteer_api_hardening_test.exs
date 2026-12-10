defmodule GlamScribeWeb.VolunteerApiHardeningTest do
  @moduledoc """
  The stricter `/api/v1` over HTTP: status codes for every refusal, typed
  lease bodies, suspended tokens, and the payloads the real workers send
  (`browser_worker/worker.js`, `GlamScribe.Volunteer.Client`).
  """
  # mutates :glam_scribe app env (tokens)
  use GlamScribeWeb.ConnCase, async: false

  import Ecto.Query
  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Client

  @browser "browser-lighton3-1b"

  setup do
    Application.put_env(:glam_scribe, Volunteer, tokens: %{"tok-lab" => "lab"})
    on_exit(fn -> Application.delete_env(:glam_scribe, Volunteer) end)

    Repo.insert!(%Item{
      id: "item-x",
      label: "Book",
      manifest_url: "https://example.org/x.json",
      pipeline: "auto",
      route: %{"expected_scripts" => ["latin"]}
    })

    for i <- 0..1 do
      Repo.insert!(%Page{
        item_id: "item-x",
        canvas_index: i,
        image_service: "https://iiif.example.org/x#{i}",
        width: 1000,
        height: 1400
      })
    end

    Volunteer.offer_item("item-x")
    Repo.update_all(Page, set: [route: %{"pipeline" => @browser}])
    {:ok, _, token} = Volunteer.register("tabby")
    %{token: token}
  end

  defp authed(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token)
  defp post_json(token, path, body), do: token |> authed() |> post(path, body)

  defp lease(token, body \\ %{"pipelines" => [@browser]}),
    do: post_json(token, ~p"/api/v1/leases", body)

  defp hold(page_id, worker) do
    Repo.update_all(from(p in Page, where: p.id == ^page_id),
      set: [leased_by: worker, lease_expires_at: DateTime.add(DateTime.utc_now(), 600, :second)]
    )
  end

  defp reading(text, pipeline \\ @browser), do: %{"text" => text, "pipeline" => pipeline}

  describe "tokens" do
    test "a suspended account gets 403 until unsuspended", %{token: token} do
      account = Repo.get_by!(Volunteer.Account, name: "tabby")
      {:ok, _} = Volunteer.suspend_account(account.id, "admin@example.com")
      assert lease(token) |> json_response(403) == %{"error" => "suspended"}
      assert token |> authed() |> get(~p"/api/v1/demand") |> json_response(403)

      {:ok, _} = Volunteer.unsuspend_account(account.id)
      assert lease(token) |> json_response(200)
    end
  end

  describe "lease bodies are typed" do
    test "malformed fields are 422, not 500", %{token: token} do
      for {body, error} <- [
            {%{"item_id" => 5}, "invalid_item_id"},
            {%{"item_id" => %{"id" => "x"}}, "invalid_item_id"},
            {%{"item_id" => String.duplicate("i", 201)}, "invalid_item_id"},
            {%{"pipelines" => "glm"}, "invalid_pipelines"},
            {%{"pipelines" => [1]}, "invalid_pipelines"},
            {%{"pipelines" => List.duplicate("p", 33)}, "invalid_pipelines"},
            {%{"tasks" => [String.duplicate("t", 65)]}, "invalid_tasks"},
            {%{"scripts" => "latin"}, "invalid_scripts"}
          ] do
        assert lease(token, body) |> json_response(422) == %{"error" => error}
      end

      assert lease(token, %{"pipelines" => [@browser], "item_id" => "item-x"})
             |> json_response(200)
    end
  end

  describe "result submissions" do
    test "page ids must be exact positive integers", %{token: token} do
      for id <- ["12abc", "abc", "0", "-3", "99999999999999999999999", "1.5"] do
        assert post_json(token, "/api/v1/leases/#{id}", reading("x")) |> json_response(404)

        assert post_json(token, "/api/v1/leases/#{id}", %{
                 "task" => "route",
                 "classification" => %{}
               })
               |> json_response(404)
      end
    end

    test "every refusal has its status", %{token: token} do
      [p0, p1] = Repo.all(from p in Page, order_by: p.canvas_index)

      # nobody's lease
      assert post_json(token, ~p"/api/v1/leases/#{p0.id}", reading("x")) |> json_response(409) ==
               %{"error" => "not_leased"}

      # an expired lease of the caller's own
      Repo.update_all(from(p in Page, where: p.id == ^p0.id),
        set: [leased_by: "tabby", lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

      assert post_json(token, ~p"/api/v1/leases/#{p0.id}", reading("x")) |> json_response(409) ==
               %{"error" => "lease_expired"}

      # unrouted
      hold(p0.id, "tabby")
      Repo.update_all(from(p in Page, where: p.id == ^p0.id), set: [route: nil])

      assert post_json(token, ~p"/api/v1/leases/#{p0.id}", reading("x")) |> json_response(409) ==
               %{"error" => "unrouted"}

      # a command-line pipeline with a browser token
      Repo.update_all(from(p in Page, where: p.id == ^p1.id),
        set: [route: %{"pipeline" => "chandra-page"}]
      )

      hold(p1.id, "tabby")

      assert post_json(token, ~p"/api/v1/leases/#{p1.id}", reading("x", "chandra-page"))
             |> json_response(403) == %{"error" => "pipeline_not_allowed"}

      # the wrong pipeline
      Repo.update_all(from(p in Page, where: p.id == ^p1.id),
        set: [route: %{"pipeline" => @browser}]
      )

      assert post_json(token, ~p"/api/v1/leases/#{p1.id}", reading("x", "browser-glm"))
             |> json_response(422) == %{"error" => "pipeline_mismatch"}

      # bad types: 422 with the details, nothing stored, lease kept
      bad =
        reading("x")
        |> Map.put("regions", [
          %{"bbox" => [0, 0, 1, 1], "label" => "text", "text" => %{"x" => 1}}
        ])
        |> Map.put("provenance", %{"elapsed_ms" => "slow"})

      body = post_json(token, ~p"/api/v1/leases/#{p1.id}", bad) |> json_response(422)
      assert body["error"] == "invalid_submission"

      assert %{"regions" => [%{"text" => [_]}], "provenance" => %{"elapsed_ms" => [_]}} =
               body["details"]

      too_long =
        post_json(token, ~p"/api/v1/leases/#{p1.id}", reading(String.duplicate("a", 200_001)))

      assert %{"text" => ["should be at most 200000 character(s)"]} =
               json_response(too_long, 422)["details"]

      assert Repo.get!(Page, p1.id).leased_by == "tabby"
    end

    test "the real browser payload is accepted, a single reading settling the page",
         %{token: token} do
      unit = lease(token) |> json_response(200)

      # what worker.js posts in region mode
      body = %{
        "text" => "Una página\n\nde texto",
        "regions" => [
          %{
            "bbox" => [102, 88, 905, 210],
            "label" => "text",
            "raw_label" => "text",
            "score" => 0.9731,
            "order" => 0,
            "text" => "Una página",
            "model" => @browser,
            "tier" => 1
          },
          %{
            "bbox" => [100, 230, 900, 1300],
            "label" => "image",
            "raw_label" => "image",
            "score" => 0.88,
            "order" => 1,
            "text" => nil,
            "model" => nil,
            "tier" => 1
          }
        ],
        "pipeline" => @browser,
        "provenance" => %{
          "runtime" => "transformers.js@3.8.0",
          "model" => "lighton3-1b",
          "device" => "webgpu",
          "dtype" => "q4",
          "elapsed_ms" => 15234,
          "image_size" => [1555, 2400],
          "new_tokens" => 812,
          "read" => %{"max_side" => 1540, "mode" => "regions", "whole_page" => false},
          "route" => unit["route"],
          "layout_model" => "pp-doclayout-v3",
          "layout_ms" => 812.4000000357628,
          "layout_device" => "webgpu"
        }
      }

      resp = post_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", body)
      assert %{"status" => "accepted"} = json_response(resp, 201)

      [c] = Repo.all(Volunteer.Contribution)
      assert c.provenance["layout_ms"] == 812 and c.provenance["image_size"] == [1555, 2400]
      assert length(c.regions) == 2
      assert %Page{status: "done", replication: 1} = Repo.get!(Page, unit["page_id"])
    end

    test "a page read without DRY records it; a non-boolean dry is refused", %{token: token} do
      unit = lease(token) |> json_response(200)
      read = %{"max_side" => 2000, "mode" => "page", "max_new_tokens" => 8192}

      bad = reading("x") |> Map.put("provenance", %{"read" => Map.put(read, "dry", "no")})
      resp = post_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", bad)

      assert %{"provenance" => %{"read" => ["has invalid dry"]}} =
               json_response(resp, 422)["details"]

      ok = reading("x") |> Map.put("provenance", %{"read" => Map.put(read, "dry", false)})
      resp = post_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", ok)
      assert %{"status" => "accepted"} = json_response(resp, 201)
      assert [%{provenance: %{"read" => %{"dry" => false}}}] = Repo.all(Volunteer.Contribution)
    end

    test "a page read with another prompt records it; a non-string one is refused", %{
      token: token
    } do
      unit = lease(token) |> json_response(200)
      read = %{"max_side" => 1540, "mode" => "page"}

      bad = reading("x") |> Map.put("provenance", %{"read" => Map.put(read, "prompt", 1)})
      resp = post_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", bad)

      assert %{"provenance" => %{"read" => ["has invalid prompt"]}} =
               json_response(resp, 422)["details"]

      ok =
        reading("x") |> Map.put("provenance", %{"read" => Map.put(read, "prompt", "grounding")})

      resp = post_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", ok)
      assert %{"status" => "accepted"} = json_response(resp, 201)

      assert [%{provenance: %{"read" => %{"prompt" => "grounding"}}}] =
               Repo.all(Volunteer.Contribution)
    end

    test "the command-line client's real result shape is accepted and trusted" do
      Repo.update_all(Page, set: [route: %{"pipeline" => "glm-gguf"}])

      region = %{
        bbox: [10.5, 20.25, 500.0, 300.0],
        label: "text",
        raw_label: "text",
        score: 0.95,
        order: 0,
        area: 0.12,
        text: "Read locally",
        model: "glm-ocr-gguf",
        tier: 1,
        flags: [:repetition],
        attempts: [
          %{
            model: "glm-ocr-gguf",
            tier: 1,
            ok: true,
            flags: [],
            ms: 1234,
            tokens: 56,
            confidence: %{mean_logprob: -0.05, low_rate: 0.01, min_logprob: -2.1, n: 50}
          },
          %{model: "x", tier: 2, ok: false, flags: [:error], ms: 0, tokens: 0, error: "timeout"}
        ]
      }

      opts = [
        server: "http://ocr.test",
        token: "tok-lab",
        pipelines: ["glm-gguf"],
        once: true,
        idle_ms: 0,
        process_route: fn _, route ->
          {:ok,
           %{
             text: "Read locally",
             regions: [region],
             elapsed_ms: 2000,
             route: route,
             layout_model: "pp-doclayout-v3",
             tiers_used: %{1 => 1},
             flagged: 1
           }}
        end,
        req_options: [plug: GlamScribeWeb.Endpoint, retry: false]
      ]

      assert {:ok, 2} = Client.run(opts)

      page = Repo.one!(from p in Page, where: p.canvas_index == 0)
      assert page.status == "done" and page.text == "Read locally"
      assert [%{"flags" => ["repetition"], "attempts" => [_, _]}] = page.regions
      assert page.stats["client"] =~ "glam_scribe/" and page.stats["tiers_used"] == %{"1" => 1}

      [r] = GlamScribe.Dataset.regions(page)
      assert r["confidence"] == Float.round(:math.exp(-0.05), 4)
    end
  end

  describe "NUL characters (JSON allows \\u0000; PostgreSQL text and jsonb don't)" do
    # as a browser sends it: a JSON body
    defp post_raw_json(token, path, body),
      do:
        token
        |> authed()
        |> put_req_header("content-type", "application/json")
        |> post(path, Jason.encode!(body))

    test "are dropped from a reading, its regions and provenance, which is stored", %{
      token: token
    } do
      unit = lease(token) |> json_response(200)

      resp =
        post_raw_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", %{
          "text" => "motto : Our\u0000 Second",
          "pipeline" => @browser,
          "regions" => [%{"bbox" => [0, 0, 10, 10], "label" => "text", "text" => "Our\u0000"}],
          "provenance" => %{"device" => "web\u0000gpu"}
        })

      assert %{"id" => id} = json_response(resp, 201)
      c = Repo.get!(GlamScribe.Volunteer.Contribution, id)
      assert c.text == "motto : Our Second"
      assert c.provenance["device"] == "webgpu"
      assert [%{"text" => "Our"} | _] = c.regions
    end

    test "are dropped from a route classification", %{token: token} do
      Repo.update_all(Page, set: [route: nil])
      unit = lease(token, %{"pipelines" => [], "tasks" => ["route"]}) |> json_response(200)

      resp =
        post_raw_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", %{
          "task" => "route",
          "classification" => %{
            "scripts" => ["latin\u0000"],
            "material" => "printed\u0000",
            "layout" => "simple",
            "has_text" => true,
            "rotate" => 0
          }
        })

      assert json_response(resp, 201)["pipeline"]
      assert Repo.get!(Page, unit["page_id"]).route["material"] == "printed"
    end
  end

  describe "route submissions" do
    test "an untrusted 'none' over HTTP is a proposal", %{token: token} do
      Repo.update_all(Page, set: [route: nil])
      unit = lease(token, %{"pipelines" => [], "tasks" => ["route"]}) |> json_response(200)

      blank = %{
        "scripts" => ["latin"],
        "material" => "printed",
        "layout" => "simple",
        "has_text" => false,
        "rotate" => 0
      }

      resp =
        post_json(token, ~p"/api/v1/leases/#{unit["page_id"]}", %{
          "task" => "route",
          "classification" => blank
        })

      assert json_response(resp, 201) == %{"status" => "proposed", "pipeline" => "none"}
      page = Repo.get!(Page, unit["page_id"])
      # checked by reading the page
      assert page.status == "offered" and page.route["check"] == "blank"
      assert page.route_proposal["pipeline"] == "none"

      # someone else's route lease is refused
      unit2 = lease(token, %{"pipelines" => [], "tasks" => ["route"]}) |> json_response(200)

      assert post_json("tok-lab", ~p"/api/v1/leases/#{unit2["page_id"]}", %{
               "task" => "route",
               "classification" => blank
             })
             |> json_response(409) == %{"error" => "not_leased"}

      # it's not sorted again
      hold(unit["page_id"], "lab")

      assert post_json("tok-lab", ~p"/api/v1/leases/#{unit["page_id"]}", %{
               "task" => "route",
               "classification" => blank
             })
             |> json_response(409) == %{"error" => "already_routed"}
    end
  end
end
