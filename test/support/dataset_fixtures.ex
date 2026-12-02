defmodule GlamScribe.DatasetFixtures do
  @moduledoc "Items and finished pages shaped like real ones, for the dataset/IIIF tests."

  alias GlamScribe.Repo
  alias GlamScribe.Library.{Item, Page}

  @v2_id "0b6a2f0e-1111-4c2a-9a3e-5d6f7a8b9c0d"
  @v2_url "https://figgy.princeton.edu/concern/scanned_resources/#{@v2_id}/manifest"

  def v2_id, do: @v2_id
  def v2_url, do: @v2_url
  def fixture_path(name), do: Path.join([__DIR__, "fixtures", name])
  def fixture_json(name), do: name |> fixture_path() |> File.read!() |> Jason.decode!()

  def insert_item(attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Item{
          id: @v2_id,
          label: "Ἡ Καθημερινή, 1925",
          manifest_url: @v2_url,
          status: "done",
          page_count: 2,
          route: %{"language" => "Greek, Modern (1453-)", "expected_scripts" => ["greek"]}
        },
        attrs
      )
    )
  end

  @doc """
  Canvas 0: read by a browser volunteer, with regions (corner boxes) out of
  reading order, a page number, and a figure. Canvas 1: read whole-page by
  the command-line worker (no region text).
  """
  def insert_pages(item) do
    canvas = fn n -> "#{item.manifest_url}/canvas/p#{n}" end

    p0 =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 0,
        canvas_id: canvas.(1),
        label: "[1]",
        image_service: "https://iiif-cloud.princeton.edu/iiif/2/aa%2Fbb%2Fp1",
        width: 4000,
        height: 6000,
        status: "done",
        pipeline: "volunteer:browser-glm",
        text: "raw",
        regions: [
          %{
            "bbox" => [100.4, 900.6, 3900.2, 2000.0],
            "label" => "text",
            "order" => 1,
            "text" => "Δεύτερη παράγραφος.",
            "model" => "browser-glm",
            "score" => 0.91,
            "tier" => 1,
            "attempts" => [
              %{
                "tier" => 1,
                "confidence" => %{"mean_logprob" => -0.1, "low_rate" => 0.0, "n" => 9}
              }
            ]
          },
          %{
            "bbox" => [100, 100, 3900, 800],
            "label" => "title",
            "order" => 0,
            "text" => "Ἡ Καθημερινή",
            "model" => "browser-glm"
          },
          %{
            "bbox" => [1900, 5800, 2100, 5950],
            "label" => "page_number",
            "order" => 3,
            "text" => "1"
          },
          %{"bbox" => [500, 2100, 4100, 5000], "label" => "figure", "order" => 2, "text" => nil}
        ],
        stats: %{
          "worker" => "alice",
          "contributions" => 2,
          "runtime" => "onnxruntime-web",
          "model" => "browser-glm",
          "elapsed_ms" => 1234,
          "layout_model" => "pp_doclayout_v3",
          "route" => %{"pipeline" => "browser-glm", "routed_by" => "bob"}
        },
        route: %{
          "pipeline" => "browser-glm",
          "reason" => "Greek print",
          "scripts" => ["greek"],
          "language" => "Greek, Modern (1453-)",
          "rotate" => 0,
          "routed_by" => "bob",
          "input" => "raw"
        }
      })

    p1 =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 1,
        canvas_id: canvas.(2),
        label: "[2]",
        image_service: "https://iiif-cloud.princeton.edu/iiif/2/aa%2Fbb%2Fp2",
        width: 3900,
        height: 6100,
        status: "done",
        pipeline: "volunteer:glm-gguf",
        text: "2\nΣελίδα δύο.",
        regions: [%{"bbox" => [0, 0, 3900, 6100], "label" => "text", "order" => 0, "text" => nil}],
        stats: %{
          "worker" => "carol",
          "client" => "glam_scribe/0.1.0",
          "models" => [%{"name" => "glm-ocr-gguf", "backend" => "llama"}],
          "contributions" => 1
        },
        route: nil
      })

    [p0, p1]
  end
end
