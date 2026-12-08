defmodule GlamScribe.Export.AltoGoldenTest do
  # ALTO output pinned byte for byte: the fixtures were written by
  # GlamScribe.Export.Alto before its geometry moved to
  # GlamScribe.Export.Layout, so they prove the refactor changed nothing
  # (and catch any later change that should bump the ALTO zip's ETag).
  use ExUnit.Case, async: true

  alias GlamScribe.Export.Alto

  @dir Path.expand("../../support/fixtures/alto/golden", __DIR__)

  defp record(attrs) do
    Map.merge(
      %{
        "canvas_index" => 2,
        "canvas_id" => "https://ocr.example.org/iiif/items/X/canvas/2",
        "image_service" => "https://images.example.org/iiif/2/p3?a=1&b=<2>",
        "width" => 1000,
        "height" => 2000,
        "text" => "",
        "regions" => [],
        "languages" => ["en"],
        "provenance" => %{"models" => ["model-a", "model-b"]},
        "updated_at" => "2026-12-01T10:00:00Z"
      },
      attrs
    )
  end

  defp region(id, [x, y, w, h], text),
    do: %{"id" => id, "bbox" => [x, y, w, h], "text" => text, "label" => "text"}

  defp cases do
    [
      rich:
        record(%{
          "languages" => ["he"],
          "regions" => [
            region(
              "r0",
              [100, 100, 800, 200],
              "## Fish & <chips> \"q\" 'a'\n\n| One | **Two** |\n|---|---|\n| 3 | 4 |"
            ),
            region("r1", [0, 0, 0, 50], "no area"),
            region(
              "r2",
              [100, 400, 777, 333],
              "שלום עולם ומלואו\nἩ Καθημερινή 東京 مرحبا\n1. שלום abc"
            ),
            region("r3", [10, 900, 50, 7], "<p>one <b>two</b> three</p><p>four</p>"),
            region("r4", [10, 950, 3, 1], "aaaaaaaaaaaaaaa b c d e f")
          ]
        }),
      whole_page:
        record(%{"text" => "Whole page\nread at   once\n\n\n> quoted", "languages" => ["el"]}),
      no_size:
        record(%{
          "width" => nil,
          "height" => nil,
          "languages" => [],
          "provenance" => nil,
          "regions" => [
            region("r0", [10, 20, 300, 400], "x y"),
            region("r1", [5, 500, 31, 17], "z")
          ]
        }),
      nothing_known: %{"canvas_index" => 0, "text" => "x\u0001y"},
      unread: nil
    ]
  end

  for name <- [:rich, :whole_page, :no_size, :nothing_known, :unread] do
    test "#{name} is unchanged" do
      record = Keyword.fetch!(cases(), unquote(name))
      xml = Alto.document(record, canvas_index: 7)
      assert xml == File.read!(Path.join(@dir, "#{unquote(name)}.xml"))
    end
  end
end
