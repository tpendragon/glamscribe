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

  The *transcription* (`transcription/4`, `transcription_page/5`) is the
  same OCR as an `AnnotationCollection` whose annotations target the
  **source** manifest's canvases in place, for viewers showing the
  original manifest rather than our fork: `\#{base}/transcription.json`,
  one `AnnotationPage` per finished canvas at
  `\#{base}/transcription/canvas/n/annotations.json`, linked by
  `next`/`prev`. Our forked canvases keep the source canvas's width and
  height, so the boxes need no scaling.
  """

  @iiif_context "http://iiif.io/api/presentation/3/context.json"
  @w3c_context "http://www.w3.org/ns/anno.jsonld"

  def iiif_context, do: @iiif_context
  def canvas_id(base, n), do: "#{base}/canvas/#{n}"
  def page_id(base, n), do: "#{base}/canvas/#{n}/annotations.json"
  def text_id(base, n), do: "#{base}/canvas/#{n}/text.txt"
  def transcription_id(base), do: "#{base}/transcription.json"
  def transcription_page_id(base, n), do: "#{base}/transcription/canvas/#{n}/annotations.json"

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

  @doc """
  Annotations for one record, in reading order, on our forked canvas; or,
  with `target: canvas_id`, on that canvas (the source manifest's), their
  ids then under `\#{base}/transcription/canvas/n`.
  """
  def annotations(base, %{"canvas_index" => n} = record, opts \\ []) do
    {id_base, canvas} =
      case opts[:target] do
        nil -> {canvas_id(base, n), canvas_id(base, n)}
        target -> {"#{base}/transcription/canvas/#{n}", target}
      end

    language = List.first(record["languages"] || [])

    for seg <- segments(record) do
      target =
        case seg.box do
          {x, y, w, h} -> "#{canvas}#xywh=#{x},#{y},#{w},#{h}"
          nil -> canvas
        end

      annotation("#{id_base}/annotation/#{seg.key}", seg.text, language, target)
    end
  end

  @doc """
  A record's annotation texts, in reading order: each region with text and
  an area (`key` its id, `box` its `{x, y, w, h}`), or, where none has, the
  page's text on the whole canvas (`key` `"page"`, `box` nil). Search
  indexes the same pieces (`GlamScribe.Search`), so a hit's id and box are
  its annotation's.
  """
  def segments(record) do
    regions =
      for %{"text" => t, "bbox" => [x, y, w, h]} = r <- record["regions"] || [],
          is_binary(t),
          w > 0 and h > 0,
          do: %{key: r["id"], text: t, box: {x, y, w, h}, label: r["label"]}

    cond do
      regions != [] -> regions
      record["text"] in [nil, ""] -> []
      true -> [%{key: "page", text: record["text"], box: nil, label: nil}]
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

  @doc """
  The transcription: a Presentation 3 `AnnotationCollection` of every
  annotation of an item (`total`), on the source manifest's canvases,
  pointing at its first and last pages. `records` are the item's finished
  pages (`GlamScribe.Dataset.item_records/1`), in canvas order.
  """
  def transcription(base, label, records) do
    total = records |> Enum.map(&length(annotations(base, &1))) |> Enum.sum()

    collection = %{
      "@context" => @iiif_context,
      "id" => transcription_id(base),
      "type" => "AnnotationCollection",
      "label" => %{"none" => [label]},
      "total" => total
    }

    case {List.first(records), List.last(records)} do
      {nil, nil} ->
        collection

      {first, last} ->
        Map.merge(collection, %{
          "first" => page_ref(base, first["canvas_index"]),
          "last" => page_ref(base, last["canvas_index"])
        })
    end
  end

  @doc """
  Canvas `n`'s page of the transcription, its annotations on
  `source_canvas` (the source manifest's canvas id). `record` may be nil
  (not read yet: no annotations). `prev` / `next` are the neighbouring
  finished canvases' indexes, or nil.
  """
  def transcription_page(base, n, source_canvas, record, {prev, next}) do
    %{
      "@context" => @iiif_context,
      "id" => transcription_page_id(base, n),
      "type" => "AnnotationPage",
      "partOf" => [%{"id" => transcription_id(base), "type" => "AnnotationCollection"}],
      "items" => if(record, do: annotations(base, record, target: source_canvas), else: [])
    }
    |> then(&if(prev, do: Map.put(&1, "prev", page_ref(base, prev)), else: &1))
    |> then(&if(next, do: Map.put(&1, "next", page_ref(base, next)), else: &1))
  end

  defp page_ref(base, n),
    do: %{"id" => transcription_page_id(base, n), "type" => "AnnotationPage"}
end
