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
  `navDate`, `provider`, `homepage`, thumbnails. The source is linked with
  `seeAlso` (type `Manifest`), next to our JSON Lines dataset; the plain text
  is a `rendering`. The item's institution (`GlamScribe.Institutions`), when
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
    by_id = Map.new(records, &{&1["canvas_id"], &1})
    by_index = Map.new(records, &{&1["canvas_index"], &1})

    canvases =
      source
      |> source_canvases(pages)
      |> Enum.with_index()
      |> Enum.map(fn {c, n} ->
        record =
          case Map.get(by_id, c.source_id) || Map.get(by_index, n) do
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
      "metadata" => metadata(src["metadata"], v2?) ++ license_md ++ institution_md(item),
      "requiredStatement" => required_statement(src, v2?),
      "rights" => rights,
      "viewingDirection" => src["viewingDirection"] || item.viewing_direction,
      "behavior" => behavior(src, v2?),
      "navDate" => src["navDate"],
      "provider" => if(v2?, do: nil, else: src["provider"]),
      "thumbnail" => thumbnails(src["thumbnail"]),
      "homepage" =>
        [
          %{
            "id" => urls.homepage,
            "type" => "Text",
            "label" => %{"en" => ["GlamScribe item page"]},
            "format" => "text/html"
          }
        ] ++ if(v2?, do: [], else: List.wrap(src["homepage"])),
      "seeAlso" => [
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
      ],
      "rendering" => [
        %{
          "id" => urls.text,
          "type" => "Text",
          "label" => %{"en" => ["OCR text"]},
          "format" => "text/plain"
        }
      ],
      "items" => canvases
    }
    |> Enum.reject(fn {_k, v} -> v in [nil, [], %{}] end)
    |> Map.new()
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

  # ---- canvases --------------------------------------------------------------

  # normalized: %{source_id, label, width, height, image, thumbnail}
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
        thumbnail: thumbnails(c["thumbnail"])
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
        thumbnail: c["thumbnail"]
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
        thumbnail: nil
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
      "annotations" => [Annotations.annotation_page(base, n, record)]
    }
    |> reject_nil()
  end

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

  defp reject_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
end
