defmodule GlamScribe.IIIF.Annotations do
  @moduledoc """
  OCR as IIIF / W3C Web Annotations, built from `glam_scribe.page/2` records
  (`GlamScribe.Dataset`).

  Every region with text becomes one `supplementing` annotation whose body
  is a plain-text `TextualBody` (with a BCP 47 `language` when the catalog
  names one) and whose target is `<canvas>#xywh=x,y,w,h` in the canvas's
  pixel space (our canvases have the full-resolution image size, so the
  record's `[x, y, w, h]` boxes apply directly). A page with no region text
  (read whole-page) gets one annotation on the whole canvas.

  `base` is the forked item's IIIF base URL,
  `https://<host>/iiif/items/<item_id>`; canvas `n` is `\#{base}/canvas/n`,
  its annotation page `\#{base}/canvas/n/annotations.json` and its text,
  as plain text, `\#{base}/canvas/n/text.txt` (`text_id/2`).
  """

  @iiif_context "http://iiif.io/api/presentation/3/context.json"
  @w3c_context "http://www.w3.org/ns/anno.jsonld"

  def canvas_id(base, n), do: "#{base}/canvas/#{n}"
  def page_id(base, n), do: "#{base}/canvas/#{n}/annotations.json"
  def text_id(base, n), do: "#{base}/canvas/#{n}/text.txt"

  @doc """
  The AnnotationPage for canvas `n`. `record` may be nil (page not finished:
  an empty page). `context: true` adds `@context` for serving standalone.
  """
  def annotation_page(base, n, record, opts \\ []) do
    page = %{
      "id" => page_id(base, n),
      "type" => "AnnotationPage",
      "items" => if(record, do: annotations(base, record), else: [])
    }

    if opts[:context], do: Map.put(page, "@context", @iiif_context), else: page
  end

  @doc "Annotations for one record, in reading order."
  def annotations(base, %{"canvas_index" => n} = record) do
    canvas = canvas_id(base, n)
    language = List.first(record["languages"] || [])

    region_annos =
      for %{"text" => t, "bbox" => [x, y, w, h]} = r <- record["regions"] || [],
          is_binary(t),
          w > 0 and h > 0 do
        annotation(
          "#{canvas}/annotation/#{r["id"]}",
          t,
          language,
          "#{canvas}#xywh=#{x},#{y},#{w},#{h}"
        )
      end

    cond do
      region_annos != [] -> region_annos
      record["text"] in [nil, ""] -> []
      true -> [annotation("#{canvas}/annotation/page", record["text"], language, canvas)]
    end
  end

  defp annotation(id, text, language, target) do
    body =
      %{"type" => "TextualBody", "value" => text, "format" => "text/plain"}
      |> then(&if(language, do: Map.put(&1, "language", language), else: &1))

    %{
      "id" => id,
      "type" => "Annotation",
      "motivation" => "supplementing",
      "body" => body,
      "target" => target
    }
  end

  @doc """
  A W3C `AnnotationCollection` of every annotation of an item, as one
  embedded `AnnotationPage` (`first`), targets on our forked canvases.
  """
  def collection(id, label, base, records) do
    items = Enum.flat_map(records, &annotations(base, &1))

    %{
      "@context" => @w3c_context,
      "id" => id,
      "type" => "AnnotationCollection",
      "label" => label,
      "total" => length(items),
      "first" => %{
        "id" => id <> "#page-1",
        "type" => "AnnotationPage",
        "partOf" => id,
        "startIndex" => 0,
        "items" => items
      }
    }
  end
end
