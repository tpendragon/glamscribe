defmodule OcrRunnerWeb.RateLimitsTest do
  # M1/M2: lease and request limits. Sets low limits in the app env (and
  # resets the shared counters), so not async.
  use OcrRunnerWeb.ConnCase, async: false

  alias OcrRunner.{RateLimiter, Repo, Volunteer}
  alias OcrRunner.Library.{Item, Page}

  defp put_config(key, values) do
    old = Application.get_env(:ocr_runner, key)
    Application.put_env(:ocr_runner, key, Keyword.merge(old || [], values))

    on_exit(fn ->
      if old,
        do: Application.put_env(:ocr_runner, key, old),
        else: Application.delete_env(:ocr_runner, key)
    end)
  end

  setup do
    RateLimiter.reset()

    put_config(Volunteer,
      tokens: %{"tok-cli" => "cli-worker"},
      leases_per_hour: [browser: 2, trusted: 3]
    )

    item =
      Repo.insert!(%Item{
        id: "rl-item",
        label: "Book",
        manifest_url: "https://example.org/m.json",
        pipeline: "auto"
      })

    for i <- 0..5 do
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: i,
        image_service: "https://iiif.example.org/rl/#{i}"
      })
    end

    Volunteer.offer_item(item.id)
    Repo.update_all(Page, set: [route: %{"pipeline" => "browser-lighton3-1b"}])
    :ok
  end

  defp authed(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  describe "leases per account per hour" do
    test "granted leases count; past the limit it's rate_limited until the hour turns" do
      t0 = ~U[2026-11-29 10:00:00Z]
      at = &[browser_only: true, now: DateTime.add(t0, &1)]

      assert {:ok, _} = Volunteer.lease("tab", at.(0))
      assert {:ok, _} = Volunteer.lease("tab", at.(1))
      # 10:00:02, so 3598 s until the window ends
      assert Volunteer.lease("tab", at.(2)) == {:error, {:rate_limited, 3598}}

      # other accounts have their own count
      assert {:ok, _} = Volunteer.lease("other-tab", at.(2))

      # a new hour, a new allowance
      assert {:ok, _} = Volunteer.lease("tab", at.(3600))
    end

    test "polling without work doesn't use it up" do
      for _ <- 1..5,
          do: assert(Volunteer.lease("sorter", tasks: ["route"], browser_only: true) == :none)

      assert {:ok, _} = Volunteer.lease("sorter", browser_only: true)
    end

    test "trusted tokens have their own limit" do
      assert Volunteer.leases_per_hour(false) == 3
      for _ <- 1..3, do: assert({:ok, _} = Volunteer.lease("cli"))
      assert {:error, {:rate_limited, _}} = Volunteer.lease("cli")
    end

    test "the API answers 429 with Retry-After" do
      for _ <- 1..3 do
        assert build_conn()
               |> authed("tok-cli")
               |> post(~p"/api/v1/leases", %{"pipelines" => ["browser-lighton3-1b"]})
               |> response(200)
      end

      conn =
        build_conn()
        |> authed("tok-cli")
        |> post(~p"/api/v1/leases", %{"pipelines" => ["browser-lighton3-1b"]})

      assert %{"error" => "rate_limited", "retry_after" => secs} = json_response(conn, 429)
      assert get_resp_header(conn, "retry-after") == [to_string(secs)]
      assert secs in 1..3600
    end
  end

  describe "/api/v1 requests per minute" do
    test "per token: 429 with Retry-After past the limit" do
      put_config(OcrRunnerWeb.Plugs.RateLimit, per_token_per_minute: 2)

      for _ <- 1..2,
          do:
            assert(build_conn() |> authed("tok-cli") |> get(~p"/api/v1/demand") |> response(200))

      conn = build_conn() |> authed("tok-cli") |> get(~p"/api/v1/demand")
      assert %{"error" => "rate_limited", "retry_after" => secs} = json_response(conn, 429)
      assert get_resp_header(conn, "retry-after") == [to_string(secs)]
      assert secs in 1..60

      # another account isn't affected
      {:ok, _, token} = Volunteer.register("Fresh")
      assert build_conn() |> authed(token) |> get(~p"/api/v1/demand") |> response(200)
    end

    test "per IP: before token checks, so bad tokens can't flood the database" do
      put_config(OcrRunnerWeb.Plugs.RateLimit, per_ip_per_minute: 2)

      for _ <- 1..2,
          do: assert(build_conn() |> authed("nope") |> get(~p"/api/v1/demand") |> response(401))

      conn = build_conn() |> authed("tok-cli") |> get(~p"/api/v1/demand")
      assert json_response(conn, 429)["error"] == "rate_limited"
      [retry] = get_resp_header(conn, "retry-after")
      assert String.to_integer(retry) in 1..60

      # the public dataset redirect under /api/v1 counts against it too
      assert build_conn() |> get(~p"/api/v1/items/rl-item/pages.jsonl") |> response(429)

      # another address is fine
      assert %{remote_ip: {10, 9, 8, 7}}
             |> then(&Map.merge(build_conn(), &1))
             |> authed("tok-cli")
             |> get(~p"/api/v1/demand")
             |> response(200)
    end

    test "the client IP comes from the configured proxy header" do
      put_config(OcrRunnerWeb.Plugs.RateLimit, per_ip_per_minute: 1)
      Application.put_env(:ocr_runner, :client_ip_header, "fly-client-ip")
      on_exit(fn -> Application.put_env(:ocr_runner, :client_ip_header, nil) end)

      from = fn ip -> build_conn() |> put_req_header("fly-client-ip", ip) |> authed("tok-cli") end

      assert from.("203.0.113.1") |> get(~p"/api/v1/demand") |> response(200)
      assert from.("203.0.113.1") |> get(~p"/api/v1/demand") |> response(429)
      assert from.("203.0.113.2") |> get(~p"/api/v1/demand") |> response(200)
    end
  end
end
