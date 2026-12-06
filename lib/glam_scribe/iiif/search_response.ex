defmodule GlamScribe.IIIF.SearchResponse do
  @moduledoc """
  IIIF Content Search answers from `GlamScribe.Search` hits.

    * **Version 1** (Mirador, Universal Viewer; Clover reads it too): an
      `sc:AnnotationList` of `resources` (the matched text on
      `canvas#xywh=...`) and `hits` (`match`, `before`, `after`), paged by
      `next` / `prev` and `within.first` / `within.last`.
    * **Version 2** (Clover prefers it): an `AnnotationPage` of `items` and,
      in `annotations`, one `contextualizing` annotation per hit whose
      `TextQuoteSelector` holds the words around it.

  A hit's target is its annotation's canvas and box: our forked canvas
  (`:item`), or the source manifest's (`:source`). `urls` gives the
  answer's own address for a page number (nil: the whole result).
  """
  alias GlamScribe.IIIF.Annotations

  @v1_context [
    "http://iiif.io/api/presentation/2/context.json",
    "http://iiif.io/api/search/1/context.json"
  ]
  @v2_context "http://iiif.io/api/search/2/context.json"

  @doc """
  `opts`: `:base` (the item's IIIF base, nil when there's no item),
  `:mode` (`:item` | `:source`), `:url` (fn page -> its address), `:page`,
  `:page_size`, `:ignored` (parameters we don't support).
  """
  def v1(%{total: total, hits: hits}, opts) do
    page = opts[:page]
    hits = Enum.map(hits, &annotate(&1, opts))
    last = last_page(total, opts[:page_size])

    within =
      %{"@type" => "sc:Layer", "total" => total}
      |> put_if(last > 0, "first", opts[:url].(0))
      |> put_if(last > 0, "last", opts[:url].(last))
      |> put_if(opts[:ignored] != [], "ignored", opts[:ignored])

    %{
      "@context" => @v1_context,
      "@id" => opts[:url].(page),
      "@type" => "sc:AnnotationList",
      "within" => within,
      "startIndex" => page * opts[:page_size],
      "resources" =>
        for h <- hits do
          %{
            "@id" => h.id,
            "@type" => "oa:Annotation",
            "motivation" => "sc:painting",
            "resource" => %{"@type" => "cnt:ContentAsText", "chars" => h.match},
            "on" => h.target
          }
        end,
      "hits" =>
        for h <- hits do
          %{
            "@type" => "search:Hit",
            "annotations" => [h.id],
            "match" => h.match,
            "before" => h.before,
            "after" => h.after
          }
        end
    }
    |> put_if(page < last, "next", opts[:url].(page + 1))
    |> put_if(page > 0 and page <= last, "prev", opts[:url].(page - 1))
  end

  def v2(%{total: total, hits: hits}, opts) do
    page = opts[:page]
    hits = Enum.map(hits, &annotate(&1, opts))
    last = last_page(total, opts[:page_size])
    ref = fn n -> %{"id" => opts[:url].(n), "type" => "AnnotationPage"} end

    part_of =
      %{"id" => opts[:url].(nil), "type" => "AnnotationCollection", "total" => total}
      |> put_if(total > 0, "first", ref.(0))
      |> put_if(total > 0, "last", ref.(last))

    %{
      "@context" => @v2_context,
      "id" => opts[:url].(page),
      "type" => "AnnotationPage",
      "partOf" => part_of,
      "startIndex" => page * opts[:page_size],
      "items" =>
        for h <- hits do
          %{
            "id" => h.id,
            "type" => "Annotation",
            "motivation" => "supplementing",
            "body" => %{"type" => "TextualBody", "value" => h.match, "format" => "text/plain"},
            "target" => h.target
          }
        end
    }
    |> put_if(hits != [], "annotations", [
      %{
        "type" => "AnnotationPage",
        "items" =>
          for h <- hits do
            %{
              "id" => h.id <> "/hit",
              "type" => "Annotation",
              "motivation" => "contextualizing",
              "target" => %{
                "type" => "SpecificResource",
                "source" => %{"id" => h.id, "type" => "Annotation"},
                "selector" => [
                  %{
                    "type" => "TextQuoteSelector",
                    "prefix" => h.before,
                    "exact" => h.match,
                    "suffix" => h.after
                  }
                ]
              }
            }
          end
      }
    ])
    |> put_if(page < last, "next", ref.(page + 1))
    |> put_if(page > 0 and page <= last, "prev", ref.(page - 1))
    |> put_if(opts[:ignored] != [], "ignored", opts[:ignored])
  end

  # a hit's annotation id and target, on our canvas or the source's
  defp annotate(hit, opts) do
    base = opts[:base]
    n = hit.canvas_index

    {canvas, prefix} =
      case opts[:mode] do
        :item -> {Annotations.canvas_id(base, n), Annotations.canvas_id(base, n)}
        :source -> {hit.canvas_id, "#{base}/transcription/canvas/#{n}"}
      end

    target =
      case hit.box do
        {x, y, w, h} -> "#{canvas}#xywh=#{x},#{y},#{w},#{h}"
        nil -> canvas
      end

    Map.merge(hit, %{
      id: "#{prefix}/annotation/#{hit.anno_key}/match/#{hit.offset}",
      target: target
    })
  end

  defp last_page(0, _size), do: 0
  defp last_page(total, size), do: div(total - 1, size)

  defp put_if(map, true, key, value), do: Map.put(map, key, value)
  defp put_if(map, false, _key, _value), do: map
end
