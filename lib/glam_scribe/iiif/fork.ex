defmodule GlamScribe.IIIF.Fork do
  @moduledoc """
  A forked IIIF Presentation 3 manifest for an item: the source manifest's
  canvases and images (Presentation 2 is converted to 3), with ids under our
  host and the OCR attached to each canvas as a `supplementing`
  AnnotationPage (`GlamScribe.IIIF.Annotations`), embedded and also
  dereferenceable at its own id.

  Carried over from the source: label, summary (v2 `description`), metadata,
  `requiredStatement` (v2 `attribution`), `rights` (v2 `license` when it is a
  Creative Commons / RightsStatements.org URI, otherwise kept as a "License"
  metadata entry), `viewingDirection`, `behavior` (v2 `viewingHint`),
  `navDate`, `provider`, `homepage`, thumbnails, and `seeAlso` on the
  manifest and on each canvas (a library's own OCR, ALTO or hOCR, and
  catalog records such as MODS; `see_also/1`). The manifest's `seeAlso`
  starts with the source manifest (type `Manifest`) and our JSON Lines
  dataset. (The item page links the source manifest for admins only, out of
  ordinary scrapers' way; the manifest JSON names it.) The plain text is a
  `rendering`, and so is each canvas's own (Cookbook 0017), once it is read:
  viewers that treat OCR on regions as text to select and search rather
  than to read (Clover, following Cookbook 0068) show it as the page's
  transcript. Each read canvas's `seeAlso` also links its OCR as ALTO XML
  (`GlamScribe.Export.Alto`) and hOCR (`GlamScribe.Export.Hocr`), after
  the source canvas's own links. The
  item's institution (`GlamScribe.Institutions`), when
  loaded, is added as a "Contributing institution" metadata entry.

  Canvas `n` is the source canvas at position `n` (the same numbering as
  `canvas_index` in the dataset); OCR records are matched to source canvases
  by canvas id, falling back to position. Without a source manifest (fetch
  failed and nothing cached) the canvases are rebuilt from the stored pages.

  `urls` (built by the web layer): `:manifest`, `:base` (the item's IIIF base,
  `.../iiif/items/<id>`), `:homepage`, `:jsonl`, `:text`, `:schema`.
  """

  alias GlamScribe.IIIF.Annotations

  @context "http://iiif.io/api/presentation/3/context.json"
  @rights_hosts ~w(creativecommons.org rightsstatements.org)

  def build(source, item, pages, records, urls) do
    base = urls.base
    by_index = Map.new(records, &{&1["canvas_index"], &1})
    # records carry GlamScribe's canvas ids; the stored pages know the source's
    index_of = for p <- pages, p.canvas_id, into: %{}, do: {p.canvas_id, p.canvas_index}

    canvases =
      source
      |> source_canvases(pages)
      |> Enum.with_index()
      |> Enum.map(fn {c, n} ->
        record =
          case Map.get(by_index, Map.get(index_of, c.source_id, n)) do
            nil -> nil
            r -> Map.put(r, "canvas_index", n)
          end

        canvas(base, n, c, record)
      end)

    src = source || %{}
    v2? = v2?(src)
    {rights, license_md} = rights(src, v2?)

    %{
      "@context" => @context,
      "id" => urls.manifest,
      "type" => "Manifest",
      "label" => lang_map(src["label"]) || lang_map(item.label || item.id),
      "summary" => lang_map(if(v2?, do: src["description"], else: src["summary"])),
      "metadata" =>
        metadata(src["metadata"], v2?) ++ license_md ++ institution_md(item) ++ holding_md(item),
      "requiredStatement" => required_statement(src, v2?),
      "rights" => rights,
      "viewingDirection" => src["viewingDirection"] || item.viewing_direction,
      "behavior" => behavior(src, v2?),
      "navDate" => src["navDate"],
      "provider" => if(v2?, do: nil, else: src["provider"]),
      "thumbnail" => thumbnails(src["thumbnail"]),
      # the holding library's own page for the item first: readers go there
      "homepage" =>
        holding_page(item) ++
          [
            %{
              "id" => urls.homepage,
              "type" => "Text",
              "label" => %{"en" => ["GlamScribe item page"]},
              "format" => "text/html"
            }
          ] ++
          Enum.reject(
            if(v2?, do: [], else: List.wrap(src["homepage"])),
            &(is_map(&1) and &1["id"] == item.homepage)
          ),
      # the source manifest and ours, then the source's links (its catalog
      # record, its own OCR)
      "seeAlso" =>
        [
          %{
            "id" => item.manifest_url,
            "type" => "Manifest",
            "label" => %{"en" => ["Source IIIF manifest"]},
            "format" => "application/ld+json",
            "profile" =>
              if(v2?,
                do: "http://iiif.io/api/presentation/2/context.json",
                else: @context
              )
          },
          %{
            "id" => urls.jsonl,
            "type" => "Dataset",
            "label" => %{"en" => ["OCR records (JSON Lines, glam_scribe.page/2)"]},
            "format" => "application/x-ndjson",
            "profile" => urls.schema
          }
        ] ++ see_also(src["seeAlso"]),
      "rendering" => [
        %{
          "id" => urls.text,
          "type" => "Text",
          "label" => %{"en" => ["OCR text"]},
          "format" => "text/plain"
        }
      ],
      "items" => canvases,
      # once a page is read
      "service" => if(records != [], do: search_services(urls[:search]))
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, [], %{}] end)
    |> Map.new()
  end

  # IIIF Content Search: version 2 for Clover, version 1 (with its profile,
  # how Mirador and the Universal Viewer find it) for the others
  defp search_services(nil), do: nil

  defp search_services(%{v1: v1, v2: v2}) do
    [
      %{"id" => v2, "type" => "SearchService2"},
      %{"id" => v1, "type" => "SearchService1", "profile" => "http://iiif.io/api/search/1/search"}
    ]
  end

  # attribution: the institution the source manifest comes from (when the
  # item's `institution` is loaded)
  defp institution_md(%{institution: %{name: name, domain: domain}}) when is_binary(name),
    do: [
      %{
        "label" => %{"en" => ["Contributing institution"]},
        "value" => %{"none" => ["#{name} (#{domain})"]}
      }
    ]

  defp institution_md(_item), do: []

  defp holding_md(%{holding: holding}) when is_binary(holding),
    do: [%{"label" => %{"en" => ["Held by"]}, "value" => %{"none" => [holding]}}]

  defp holding_md(_item), do: []

  # the holding library's page for the item (GlamScribe.IIIF.Attribution)
  defp holding_page(%{homepage: url} = item) when is_binary(url) do
    [
      %{
        "id" => url,
        "type" => "Text",
        "label" => %{"en" => ["View at #{item.holding || "the holding institution"}"]},
        "format" => "text/html"
      }
    ]
  end

  defp holding_page(_item), do: []

  # ---- canvases --------------------------------------------------------------

  # normalized: %{source_id, label, width, height, image, thumbnail, see_also}
  defp source_canvases(%{"sequences" => [seq | _]}, _pages) do
    for c <- List.wrap(seq["canvases"]) do
      img = c |> Map.get("images", []) |> List.first() || %{}
      res = Map.get(img, "resource", %{})
      svc = res |> Map.get("service") |> List.wrap() |> List.first()

      %{
        source_id: c["@id"],
        label: lang_map(c["label"]),
        width: c["width"],
        height: c["height"],
        image: %{
          "id" => res["@id"] || (svc && "#{svc["@id"]}/full/full/0/default.jpg"),
          "type" => "Image",
          "format" => res["format"] || "image/jpeg",
          "width" => res["width"] || c["width"],
          "height" => res["height"] || c["height"],
          "service" => svc && [v2_service(svc)]
        },
        thumbnail: thumbnails(c["thumbnail"]),
        see_also: see_also(c["seeAlso"])
      }
    end
  end

  defp source_canvases(%{"items" => items}, _pages) do
    for c <- items do
      body = get_in(c, ["items", Access.at(0), "items", Access.at(0), "body"]) || %{}
      body = if is_list(body), do: List.first(body) || %{}, else: body

      %{
        source_id: c["id"],
        label: lang_map(c["label"]),
        width: c["width"],
        height: c["height"],
        image: body,
        thumbnail: c["thumbnail"],
        see_also: see_also(c["seeAlso"])
      }
    end
  end

  # no source: rebuild from our stored pages (Figgy serves Image API 2)
  defp source_canvases(_, pages) do
    for p <- pages do
      %{
        source_id: p.canvas_id,
        label: lang_map(p.label),
        width: p.width,
        height: p.height,
        image: %{
          "id" => "#{p.image_service}/full/full/0/default.jpg",
          "type" => "Image",
          "format" => "image/jpeg",
          "width" => p.width,
          "height" => p.height,
          "service" => [
            %{
              "@id" => p.image_service,
              "@type" => "ImageService2",
              "profile" => "http://iiif.io/api/image/2/level2.json"
            }
          ]
        },
        thumbnail: nil,
        see_also: []
      }
    end
  end

  defp canvas(base, n, c, record) do
    id = Annotations.canvas_id(base, n)

    %{
      "id" => id,
      "type" => "Canvas",
      "label" => c.label || %{"none" => ["#{n + 1}"]},
      "width" => c.width,
      "height" => c.height,
      "thumbnail" => c.thumbnail,
      "seeAlso" =>
        case c.see_also ++ canvas_ocr(base, n, record) do
          [] -> nil
          links -> links
        end,
      "items" => [
        %{
          "id" => "#{id}/page/painting",
          "type" => "AnnotationPage",
          "items" => [
            %{
              "id" => "#{id}/annotation/painting",
              "type" => "Annotation",
              "motivation" => "painting",
              "body" => reject_nil(c.image),
              "target" => id
            }
          ]
        }
      ],
      "annotations" => [Annotations.annotation_page(base, n, record)],
      "rendering" => canvas_text(base, n, record)
    }
    |> reject_nil()
  end

  # the page's text as a file of its own, once there is some
  defp canvas_text(base, n, %{"text" => text} = record) when is_binary(text) and text != "" do
    [
      %{
        "id" => Annotations.text_id(base, n),
        "type" => "Text",
        "label" => %{"en" => ["OCR text"]},
        "format" => "text/plain",
        "language" => record["languages"]
      }
      |> reject_nil()
    ]
  end

  defp canvas_text(_base, _n, _record), do: nil

  # the page's OCR as ALTO XML (GlamScribe.Export.Alto) and hOCR
  # (GlamScribe.Export.Hocr), once there is text
  defp canvas_ocr(base, n, %{"text" => text}) when is_binary(text) and text != "" do
    [
      %{
        "id" => GlamScribe.Export.Alto.canvas_url(base, n),
        "type" => "Dataset",
        "label" => %{"en" => ["ALTO XML"]},
        "format" => "application/xml",
        "profile" => GlamScribe.Export.Alto.namespace()
      },
      %{
        "id" => GlamScribe.Export.Hocr.canvas_url(base, n),
        "type" => "Dataset",
        "label" => %{"en" => ["hOCR"]},
        "format" => "text/vnd.hocr+html",
        "profile" => GlamScribe.Export.Hocr.profile()
      }
    ]
  end

  defp canvas_ocr(_base, _n, _record), do: []

  @doc """
  A Presentation 2 image service reference as Presentation 3 expects it:
  Image API 2 services keep `@id` and get `@type: "ImageService2"`.
  """
  def v2_service(svc) do
    ctx = to_string(svc["@context"]) <> " " <> inspect(svc["profile"])

    type =
      cond do
        ctx =~ "image/3" -> "ImageService3"
        ctx =~ "image/1" -> "ImageService1"
        true -> "ImageService2"
      end

    profile =
      case svc["profile"] do
        [p | _] when is_binary(p) -> p
        p when is_binary(p) -> p
        _ -> nil
      end

    if type == "ImageService3" do
      reject_nil(%{"id" => svc["@id"], "type" => type, "profile" => profile})
    else
      reject_nil(%{"@id" => svc["@id"], "@type" => type, "profile" => profile})
    end
  end

  defp thumbnails(nil), do: nil

  defp thumbnails(thumbs) do
    thumbs
    |> List.wrap()
    |> Enum.flat_map(fn
      t when is_binary(t) ->
        [%{"id" => t, "type" => "Image"}]

      %{"@id" => id} = t ->
        svc = t["service"] |> List.wrap() |> List.first()

        [
          reject_nil(%{
            "id" => id,
            "type" => "Image",
            "format" => t["format"],
            "width" => t["width"],
            "height" => t["height"],
            "service" => svc && [v2_service(svc)]
          })
        ]

      %{"id" => _} = t ->
        [t]

      _ ->
        []
    end)
  end

  # ---- descriptive properties ----------------------------------------------

  defp v2?(src), do: Map.has_key?(src, "sequences") or Map.has_key?(src, "@id")

  @doc """
  A Presentation 2 value (string, `@value`/`@language` object, or a list of
  them) as a Presentation 3 language map. Language maps pass through.

      iex> GlamScribe.IIIF.Fork.lang_map([%{"@value" => "Livre", "@language" => "fr"}, "Book"])
      %{"fr" => ["Livre"], "none" => ["Book"]}

  Any other object stands for its `"label"`, or is dropped: Figgy's ephemera
  manifests put whole vocabulary records in metadata values.

      iex> GlamScribe.IIIF.Fork.lang_map([%{"id" => %{"id" => "f975"}, "label" => "Labor"}, %{"id" => %{"id" => "x"}}])
      %{"none" => ["Labor"]}
  """
  def lang_map(nil), do: nil
  def lang_map(""), do: nil
  def lang_map(s) when is_binary(s), do: %{"none" => [String.trim(s)]}
  def lang_map(n) when is_number(n), do: %{"none" => [to_string(n)]}

  def lang_map(%{"@value" => v} = m),
    do: %{(m["@language"] || "none") => [to_string(v)]}

  def lang_map(%{} = m) do
    cond do
      # a language map: every value a string (or number), or a list of them
      Enum.all?(m, fn {_, v} -> v |> List.wrap() |> Enum.all?(&text?/1) end) ->
        Map.new(m, fn {k, v} -> {k, Enum.map(List.wrap(v), &to_string/1)} end)

      Map.has_key?(m, "label") ->
        lang_map(m["label"])

      true ->
        nil
    end
  end

  def lang_map(list) when is_list(list) do
    list
    |> Enum.map(&lang_map/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(nil, fn m, acc ->
      Map.merge(acc || %{}, m, fn _k, a, b -> a ++ b end)
    end)
  end

  defp text?(x), do: is_binary(x) or is_number(x)

  defp metadata(nil, _), do: []
  defp metadata(list, false) when is_list(list), do: list

  defp metadata(list, true) when is_list(list) do
    for %{"label" => l, "value" => v} <- list,
        label = lang_map(l),
        value = lang_map(v),
        do: %{"label" => label, "value" => value}
  end

  defp required_statement(src, false), do: src["requiredStatement"]

  defp required_statement(src, true) do
    case lang_map(src["attribution"]) do
      nil -> nil
      value -> %{"label" => %{"en" => ["Attribution"]}, "value" => value}
    end
  end

  defp rights(src, false), do: {src["rights"], []}

  defp rights(src, true) do
    license =
      case src["license"] do
        [l | _] -> l
        l -> l
      end

    cond do
      not is_binary(license) ->
        {nil, []}

      URI.parse(license).host in @rights_hosts ->
        {license, []}

      true ->
        {nil, [%{"label" => %{"en" => ["License"]}, "value" => %{"none" => [license]}}]}
    end
  end

  @hints ~w(individuals paged continuous non-paged top facing-pages multi-part)
  defp behavior(src, false), do: src["behavior"]

  defp behavior(src, true) do
    case src["viewingHint"] do
      h when h in @hints -> [h]
      _ -> nil
    end
  end

  @doc """
  A source's `seeAlso` (Presentation 2 or 3; one link or a list) as
  Presentation 3 links: `id`, `type` (`Dataset` unless it says otherwise),
  and its `label`, `format` and `profile`; links that aren't URLs are
  dropped.

      iex> GlamScribe.IIIF.Fork.see_also(%{"@id" => "https://x.edu/1.xml", "label" => "OCR text",
      ...>   "format" => "application/xml", "profile" => "http://www.loc.gov/standards/alto/ns-v2#"})
      [%{"id" => "https://x.edu/1.xml", "type" => "Dataset", "label" => %{"none" => ["OCR text"]},
         "format" => "application/xml", "profile" => "http://www.loc.gov/standards/alto/ns-v2#"}]
  """
  def see_also(links) do
    for link <- List.wrap(links), ref = see_also_ref(link), do: ref
  end

  defp see_also_ref(url) when is_binary(url), do: see_also_ref(%{"id" => url})

  defp see_also_ref(%{} = l) do
    with id when is_binary(id) <- l["id"] || l["@id"],
         true <- String.starts_with?(id, ["https://", "http://"]) do
      reject_nil(%{
        "id" => id,
        "type" => if(is_binary(l["type"]), do: l["type"], else: "Dataset"),
        "label" => lang_map(l["label"]),
        "format" => if(is_binary(l["format"]), do: l["format"]),
        "profile" => if(is_binary(l["profile"]), do: l["profile"])
      })
    else
      _ -> nil
    end
  end

  defp see_also_ref(_), do: nil

  defp reject_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
end
