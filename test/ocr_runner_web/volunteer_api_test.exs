defmodule OcrRunnerWeb.VolunteerApiTest do
  # mutates :ocr_runner app env (tokens)
  use OcrRunnerWeb.ConnCase, async: false

  alias OcrRunner.{Repo, Volunteer}
  alias OcrRunner.Library.{Item, Page}
  alias OcrRunner.Volunteer.Client
  import Ecto.Query

  setup do
    Application.put_env(:ocr_runner, Volunteer, tokens: %{"tok-alice" => "alice"})
    on_exit(fn -> Application.delete_env(:ocr_runner, Volunteer) end)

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
    %{item: item}
  end

  defp authed(conn, token \\ "tok-alice"),
    do: put_req_header(conn, "authorization", "Bearer " <> token)

  test "rejects missing or bad tokens", %{conn: conn} do
    assert conn |> post(~p"/api/v1/leases") |> json_response(401)
    assert build_conn() |> authed("wrong") |> post(~p"/api/v1/leases") |> json_response(401)
  end

  test "lease, submit, then the page appears in the public dataset", %{conn: conn, item: item} do
    unit = conn |> authed() |> post(~p"/api/v1/leases") |> json_response(200)
    assert unit["image_service"] == "https://iiif.example.org/p0"
    assert unit["expected_scripts"] == ["latin"]

    body = %{
      "text" => "Page zero",
      "regions" => [
        %{"bbox" => [0, 0, 10, 10], "label" => "text", "order" => 0, "text" => "Page zero"}
      ],
      "pipeline" => "auto",
      "provenance" => %{"models" => [%{"name" => "glm-ocr-gguf"}]}
    }

    resp = build_conn() |> authed() |> post(~p"/api/v1/leases/#{unit["page_id"]}", body)
    assert %{"status" => "accepted"} = json_response(resp, 201)

    # resubmitting a settled page conflicts
    again = build_conn() |> authed() |> post(~p"/api/v1/leases/#{unit["page_id"]}", body)
    assert json_response(again, 409)

    data = build_conn() |> get(~p"/api/v1/items/#{item.id}/pages.jsonl") |> response(200)
    [record] = data |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert record["schema"] == "ocr_runner.page/1"
    assert record["canvas_id"] == "c0"
    assert record["text"] == "Page zero"
    assert record["pipeline"] == "volunteer:auto"
    assert record["provenance"]["worker"] == "alice"
    assert [%{"bbox" => [0, 0, 10, 10]}] = record["regions"]
  end

  test "invalid result is 422, unknown page 404", %{conn: conn} do
    unit = conn |> authed() |> post(~p"/api/v1/leases") |> json_response(200)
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

  test "dataset 404s for unknown items" do
    assert build_conn() |> get(~p"/api/v1/items/nope/pages.jsonl") |> json_response(404)
  end

  test "the volunteer client drains offered pages end to end (in-process endpoint)", %{item: item} do
    parent = self()

    fake_ocr = fn input, pipeline ->
      send(parent, {:processed, input, pipeline})

      {:ok,
       %{
         text: "text for #{input.image_service}",
         regions: [
           %{bbox: [0, 0, 1, 1], label: "text", order: 0, model: "glm-ocr-gguf", text: "t"}
         ],
         elapsed_ms: 5,
         route: %{pipeline: "glm-gguf", scripts: [:latin]},
         layout_model: "pp-doclayout-v3",
         tiers_used: %{1 => 1},
         flagged: 0
       }}
    end

    opts = [
      server: "http://ocr.test",
      token: "tok-alice",
      once: true,
      process: fake_ocr,
      idle_ms: 0,
      req_options: [plug: OcrRunnerWeb.Endpoint, retry: false]
    ]

    assert {:ok, 2} = Client.run(opts)
    assert_received {:processed, %{expected_scripts: [:latin], width: 100}, "auto"}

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
      once: true,
      idle_ms: 0,
      req_options: [plug: OcrRunnerWeb.Endpoint, retry: false]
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
end
