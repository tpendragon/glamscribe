defmodule OcrRunner.LibraryProcessPageTest do
  # global Req stub and app env (models, pipelines)
  use OcrRunner.DataCase, async: false
  use OcrRunner.HTTPStub
  use Oban.Testing, repo: OcrRunner.Repo, engine: Oban.Engines.Lite

  import ExUnit.CaptureLog
  alias OcrRunner.{HTTPStub, Library, Repo}
  alias OcrRunner.Library.{Item, Page}

  setup do
    prev =
      {Application.get_env(:ocr_runner, :models), Application.get_env(:ocr_runner, :pipelines)}

    Application.put_env(:ocr_runner, :models, %{
      "t-page" => %{
        name: "t-page",
        backend: :openai,
        url: "http://ocr.invalid",
        model: "t-page",
        mode: :page,
        prompt: "OCR",
        logprobs: false
      }
    })

    Application.put_env(:ocr_runner, :pipelines, %{"t-page" => ["t-page"]})

    on_exit(fn ->
      {m, p} = prev

      if m,
        do: Application.put_env(:ocr_runner, :models, m),
        else: Application.delete_env(:ocr_runner, :models)

      if p,
        do: Application.put_env(:ocr_runner, :pipelines, p),
        else: Application.delete_env(:ocr_runner, :pipelines)
    end)

    item =
      Repo.insert!(%Item{id: "item-pp", label: "P", manifest_url: "https://example.org/m.json"})

    page =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 0,
        image_service: "https://iiif.invalid/iiif/2/p",
        width: 1000,
        height: 2000,
        status: "queued"
      })

    %{page: page}
  end

  defp stub(reply) do
    HTTPStub.stub(fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/default.jpg") ->
          Plug.Conn.send_resp(conn, 200, "JPEG")

        conn.request_path == "/layout" ->
          Req.Test.json(conn, %{
            "width" => 500,
            "height" => 1000,
            "model" => "stub",
            "elapsed_ms" => 1,
            "regions" => [
              %{"bbox" => [10, 10, 200, 100], "label" => "text", "score" => 0.9, "order" => 0}
            ]
          })

        conn.request_path == "/v1/chat/completions" ->
          case reply do
            :error ->
              conn
              |> Plug.Conn.put_status(500)
              |> Req.Test.json(%{"detail" => "Generation failed"})

            text ->
              Req.Test.json(conn, %{
                "choices" => [%{"message" => %{"content" => text}, "finish_reason" => "stop"}],
                "usage" => %{"completion_tokens" => 5}
              })
          end
      end
    end)
  end

  test "a model failure marks the page as an error (retried), not done without text", %{
    page: page
  } do
    stub(:error)

    capture_log(fn ->
      assert {:error, {:model_failed, "t-page", _}} = Library.process_page(page.id, "t-page")
    end)

    p = Repo.get!(Page, page.id)
    assert p.status == "error"
    assert p.error =~ "model_failed"
    assert p.text == nil
  end

  test "re-processing a finished page ends done again, with the new text", %{page: page} do
    stub("First reading.")
    assert :ok = Library.process_page(page.id, "t-page")
    assert %{status: "done", text: "First reading."} = Repo.get!(Page, page.id)

    stub("Second reading.")
    assert :ok = Library.process_page(page.id, "t-page")
    assert %{status: "done", text: "Second reading."} = Repo.get!(Page, page.id)
  end

  describe "reprocess_item/2 sends pages where process_with says" do
    setup do
      on_exit(fn -> Application.delete_env(:ocr_runner, :process_with) end)
    end

    test "volunteers (the default): offered again, no local jobs", %{page: page} do
      Application.delete_env(:ocr_runner, :process_with)
      assert Library.process_with() == :volunteers
      Repo.update_all(Page, set: [status: "done", text: "old"])

      Library.reprocess_item(page.item_id, "chandra-page")

      p = Repo.get!(Page, page.id)
      assert p.status == "offered"
      assert p.route["pipeline"] == "chandra-page"
      refute_enqueued(worker: OcrRunner.Workers.ProcessPage)
    end

    test "ingest/2 with :pages queues only the selected canvases (local)" do
      Application.put_env(:ocr_runner, :process_with, :local)
      manifest = File.read!(Path.expand("../support/fixtures/manifest_v2.json", __DIR__))
      url = "https://example.org/iiif/book/manifest"
      HTTPStub.stub(&Req.Test.json(&1, Jason.decode!(manifest)))

      [first | _] = OcrRunner.IIIF.parse(Jason.decode!(manifest), url).canvases

      assert {:ok, item} = Library.ingest(url, pipeline: "t-page", pages: [first.index])
      pages = Repo.all(from p in Page, where: p.item_id == ^item.id)
      assert length(pages) == 3
      [queued] = Enum.filter(pages, &(&1.status == "queued"))
      assert queued.canvas_index == first.index

      assert [_] = all_enqueued(worker: OcrRunner.Workers.ProcessPage)
    end

    test "local: an Oban job per page", %{page: page} do
      Application.put_env(:ocr_runner, :process_with, :local)
      Library.reprocess_item(page.item_id, "t-page")
      assert Repo.get!(Page, page.id).status == "queued"

      assert_enqueued(
        worker: OcrRunner.Workers.ProcessPage,
        args: %{page_id: page.id, pipeline: "t-page"}
      )
    end
  end
end
