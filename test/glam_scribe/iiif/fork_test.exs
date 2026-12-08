defmodule GlamScribe.IIIF.ForkTest do
  use GlamScribe.DataCase, async: true

  import GlamScribe.DatasetFixtures

  alias GlamScribe.{Dataset, Library}
  alias GlamScribe.IIIF.{Annotations, Fork}

  doctest GlamScribe.IIIF.Fork

  @base "https://ocr.example.org/iiif/items/X"
  @urls %{
    manifest: @base <> "/manifest.json",
    base: @base,
    homepage: "https://ocr.example.org/items/X",
    jsonl: "https://ocr.example.org/items/X/pages.jsonl",
    text: "https://ocr.example.org/items/X/text.txt",
    schema: "https://ocr.example.org/schema/glam_scribe.page.v2.json"
  }

  setup do
    item = insert_item()
    insert_pages(item)

    %{
      item: item,
      records: Dataset.item_records(item.id),
      pages: Library.list_page_summaries(item.id)
    }
  end

  # The required/structural rules of IIIF Presentation 3 we rely on
  # (https://iiif.io/api/presentation/3.0/), checked on a whole manifest.
  defp assert_valid_v3(m) do
    assert m["@context"] == "http://iiif.io/api/presentation/3/context.json"
    assert m["type"] == "Manifest"
    assert is_binary(m["id"]) and String.starts_with?(m["id"], "https://")
    assert_lang_map(m["label"])
    assert [_ | _] = m["items"]

    for md <- m["metadata"] || [] do
      assert_lang_map(md["label"])
      assert_lang_map(md["value"])
    end

    if rs = m["requiredStatement"], do: assert_lang_map(rs["value"])

    if r = m["rights"],
      do: assert(URI.parse(r).host in ~w(creativecommons.org rightsstatements.org))

    for c <- m["items"] do
      assert c["type"] == "Canvas"
      assert is_integer(c["width"]) and is_integer(c["height"])
      assert_lang_map(c["label"])
      assert [%{"type" => "AnnotationPage", "items" => [paint]}] = c["items"]
      assert paint["type"] == "Annotation"
      assert paint["motivation"] == "painting"
      assert paint["target"] == c["id"]
      assert %{"type" => "Image", "id" => img} = paint["body"]
      assert is_binary(img)

      assert [%{"type" => "AnnotationPage", "id" => page_id, "items" => annos}] = c["annotations"]
      assert page_id == c["id"] <> "/annotations.json"

      for a <- annos do
        assert a["type"] == "Annotation"
        assert a["motivation"] == "supplementing"
        assert %{"type" => "TextualBody", "format" => "text/plain", "value" => v} = a["body"]
        assert is_binary(v)
        assert String.starts_with?(a["target"], c["id"])
      end
    end

    # no nulls anywhere: v3 omits absent properties
    refute Jason.encode!(m) =~ ":null"
  end

  defp assert_lang_map(m) do
    assert is_map(m) and map_size(m) > 0, "not a language map: #{inspect(m)}"
    for {k, v} <- m, do: assert(is_binary(k) and is_list(v) and Enum.all?(v, &is_binary/1))
  end

  test "v2 source → v3 manifest", %{item: item, records: records, pages: pages} do
    m = Fork.build(fixture_json("figgy_v2_manifest.json"), item, pages, records, @urls)
    assert_valid_v3(m)

    assert m["id"] == @urls.manifest
    assert m["label"] == %{"none" => ["Ἡ Καθημερινή, 1925"]}
    assert m["summary"] == %{"none" => ["A Greek newspaper issue."]}
    assert m["rights"] == "http://rightsstatements.org/vocab/NKC/1.0/"
    assert m["requiredStatement"]["value"] == %{"none" => ["Princeton University Library"]}
    assert m["behavior"] == ["paged"]
    assert m["viewingDirection"] == "left-to-right"
    assert m["navDate"] == "1925-01-01T00:00:00Z"

    assert %{
             "label" => %{"none" => ["Title"]},
             "value" => %{"el" => ["Ἡ Καθημερινή"], "en" => ["Kathimerini"]}
           } =
             hd(m["metadata"])

    assert [%{"id" => thumb, "type" => "Image", "service" => [%{"@type" => "ImageService2"}]}] =
             m["thumbnail"]

    assert thumb =~ "!200,150"

    # links: the source manifest and our dataset, text, item page
    assert [src, %{"id" => jsonl, "type" => "Dataset"}] = m["seeAlso"]
    assert jsonl == @urls.jsonl

    assert src == %{
             "id" => item.manifest_url,
             "type" => "Manifest",
             "label" => %{"en" => ["Source IIIF manifest"]},
             "format" => "application/ld+json",
             "profile" => "http://iiif.io/api/presentation/2/context.json"
           }

    assert [%{"id" => txt, "format" => "text/plain"}] = m["rendering"]
    assert txt == @urls.text
    assert [%{"id" => home}] = m["homepage"]
    assert home == @urls.homepage

    [c0, c1] = m["items"]
    assert c0["id"] == @base <> "/canvas/0"
    assert c0["label"] == %{"none" => ["[1]"]}
    assert {c0["width"], c0["height"]} == {4000, 6000}

    body = hd(hd(c0["items"])["items"])["body"]
    assert body["id"] =~ "aa%2Fbb%2Fp1/full/1000,/0/default.jpg"
    assert body["format"] == "image/jpeg"

    assert body["service"] == [
             %{
               "@id" => "https://iiif-cloud.princeton.edu/iiif/2/aa%2Fbb%2Fp1",
               "@type" => "ImageService2",
               "profile" => "http://iiif.io/api/image/2/level2.json"
             }
           ]

    # canvas 2: service given as a list, image id synthesized from it
    body1 = hd(hd(c1["items"])["items"])["body"]

    assert body1["id"] ==
             "https://iiif-cloud.princeton.edu/iiif/2/aa%2Fbb%2Fp2/full/full/0/default.jpg"

    assert [%{"profile" => "http://iiif.io/api/image/2/level2.json"}] = body1["service"]
    assert c1["label"] == %{"none" => ["[2]"]}

    # each read canvas's own text, for viewers that show a page's transcript
    r0 = Enum.find(records, &(&1["canvas_index"] == 0))
    assert is_binary(r0["text"]) and r0["text"] != ""

    assert [
             %{
               "id" => @base <> "/canvas/0/text.txt",
               "type" => "Text",
               "format" => "text/plain"
             } = rendering
           ] = c0["rendering"]

    assert rendering["language"] == r0["languages"]
  end

  test "a source that reordered its canvases: the OCR follows its canvas, not its position",
       %{item: item, records: records, pages: pages} do
    source = fixture_json("figgy_v2_manifest.json")
    source = update_in(source, ["sequences", Access.at(0), "canvases"], &Enum.reverse/1)

    m = Fork.build(source, item, pages, records, @urls)
    [_first, last] = m["items"]
    # page 0's text (on its source canvas, now second) lands on the second canvas
    assert [%{"items" => [_ | _] = annos}] = last["annotations"]
    assert hd(annos)["target"] =~ @base <> "/canvas/1#xywh="
    assert hd(annos)["body"]["value"] == "Ἡ Καθημερινή"
    # records name GlamScribe's canvases
    assert hd(records)["canvas_id"] == GlamScribeWeb.DataLinks.iiif_base(item.id) <> "/canvas/0"
  end

  test "annotation targets are xywh on our canvases, with language", %{
    item: item,
    records: records,
    pages: pages
  } do
    m = Fork.build(fixture_json("figgy_v2_manifest.json"), item, pages, records, @urls)
    [c0, c1] = m["items"]
    [%{"items" => annos}] = c0["annotations"]

    assert Enum.map(annos, & &1["target"]) == [
             @base <> "/canvas/0#xywh=100,100,3800,700",
             @base <> "/canvas/0#xywh=100,901,3800,1099",
             @base <> "/canvas/0#xywh=1900,5800,200,150"
           ]

    assert hd(annos)["body"] == %{
             "type" => "TextualBody",
             "value" => "Ἡ Καθημερινή",
             "format" => "text/plain",
             "language" => "el"
           }

    assert hd(annos)["id"] == @base <> "/canvas/0/annotation/r0"

    # whole-page reading: one annotation on the whole canvas
    assert [%{"items" => [whole]}] = c1["annotations"]
    assert whole["target"] == @base <> "/canvas/1"
    assert whole["body"]["value"] == "Σελίδα δύο."
  end

  test "v3 source: canvases and descriptive properties carried over", %{
    item: item,
    records: records
  } do
    m = Fork.build(fixture_json("figgy_v3_manifest.json"), item, [], records, @urls)
    assert_valid_v3(m)

    assert m["label"] == %{"en" => ["Protest flyer"]}
    assert m["summary"] == %{"en" => ["A flyer."]}
    assert m["rights"] == "http://rightsstatements.org/vocab/InC-EDU/1.0/"
    assert m["requiredStatement"]["value"] == %{"en" => ["Princeton University Library"]}
    assert [%{"type" => "Agent"}] = m["provider"]
    assert m["behavior"] == ["individuals"]
    assert [_ours, %{"id" => "https://dpul.princeton.edu/catalog/9c1d2e3f"}] = m["homepage"]
    assert [%{"type" => "Manifest", "profile" => v3}, %{"type" => "Dataset"}] = m["seeAlso"]
    assert v3 == "http://iiif.io/api/presentation/3/context.json"

    [c0] = m["items"]
    body = hd(hd(c0["items"])["items"])["body"]
    assert [%{"type" => "ImageService3", "id" => _}] = body["service"]
    # canvas ids differ from our records' ids → matched by position
    assert [%{"items" => [_ | _]}] = c0["annotations"]
  end

  test "the source's seeAlso (its catalog record, its own OCR) is carried over", %{
    item: item,
    records: records,
    pages: pages
  } do
    # Stanford's Presentation 2 manifests: MODS on the manifest, ALTO per canvas
    alto = %{
      "@id" => "https://stacks.stanford.edu/file/fc444tf1581/00002134_0001.xml",
      "label" => "OCR text",
      "format" => "application/xml",
      "profile" => "http://www.loc.gov/standards/alto/ns-v2#"
    }

    source =
      fixture_json("figgy_v2_manifest.json")
      |> Map.put("seeAlso", %{
        "@id" => "https://purl.stanford.edu/fc444tf1581.mods",
        "format" => "application/mods+xml"
      })
      |> update_in(
        ["sequences", Access.at(0), "canvases", Access.at(0)],
        &Map.put(&1, "seeAlso", [alto, "not a url", 7])
      )

    m = Fork.build(source, item, pages, records, @urls)
    assert_valid_v3(m)

    assert [_source, _ours, mods] = m["seeAlso"]

    assert mods == %{
             "id" => "https://purl.stanford.edu/fc444tf1581.mods",
             "type" => "Dataset",
             "format" => "application/mods+xml"
           }

    [c0, c1] = m["items"]

    assert c0["seeAlso"] == [
             %{
               "id" => alto["@id"],
               "type" => "Dataset",
               "label" => %{"none" => ["OCR text"]},
               "format" => "application/xml",
               "profile" => "http://www.loc.gov/standards/alto/ns-v2#"
             }
             | ours(0)
           ]

    # a read canvas without links of its own: only ours
    assert c1["seeAlso"] == ours(1)

    # Presentation 3 links keep their type; a bare URL becomes a Dataset link
    v3 =
      fixture_json("figgy_v3_manifest.json")
      |> update_in(["items", Access.at(0)], fn c ->
        Map.put(c, "seeAlso", [
          %{"id" => "https://x.org/p.hocr", "type" => "Text", "format" => "text/vnd.hocr+html"},
          "https://x.org/p.xml"
        ])
      end)

    [c] = Fork.build(v3, item, [], records, @urls)["items"]

    assert c["seeAlso"] == [
             %{
               "id" => "https://x.org/p.hocr",
               "type" => "Text",
               "format" => "text/vnd.hocr+html"
             },
             %{"id" => "https://x.org/p.xml", "type" => "Dataset"}
             | ours(0)
           ]
  end

  # our OCR of the canvas: ALTO, then hOCR
  defp ours(n) do
    [
      %{
        "id" => "#{@base}/canvas/#{n}/alto.xml",
        "type" => "Dataset",
        "label" => %{"en" => ["ALTO XML"]},
        "format" => "application/xml",
        "profile" => "http://www.loc.gov/standards/alto/ns-v4#"
      },
      %{
        "id" => "#{@base}/canvas/#{n}/hocr.html",
        "type" => "Dataset",
        "label" => %{"en" => ["hOCR"]},
        "format" => "text/vnd.hocr+html",
        "profile" => "http://kba.github.io/hocr-spec/1.2/"
      }
    ]
  end

  test "an unread canvas links no ALTO or hOCR", %{item: item, pages: pages} do
    m = Fork.build(fixture_json("figgy_v2_manifest.json"), item, pages, [], @urls)
    assert Enum.all?(m["items"], &(not Map.has_key?(&1, "seeAlso")))

    # read, but nothing on it: no ALTO or hOCR either
    [record | _] = Dataset.item_records(item.id)
    m = Fork.build(nil, item, pages, [%{record | "text" => ""}], @urls)
    refute Map.has_key?(hd(m["items"]), "seeAlso")
  end

  test "the item's institution is credited in metadata", %{item: item} do
    src = %{"@id" => "x", "label" => "L", "sequences" => [%{"canvases" => []}]}
    inst = %GlamScribe.Library.Institution{name: "Yale University", domain: "yale.edu"}

    m = Fork.build(src, %{item | institution: inst}, [], [], @urls)

    assert %{
             "label" => %{"en" => ["Contributing institution"]},
             "value" => %{"none" => ["Yale University (yale.edu)"]}
           } in m["metadata"]

    # not loaded (or none): nothing added
    refute Fork.build(src, item, [], [], @urls)["metadata"]
  end

  test "the holding library's page comes first, and its archive is credited", %{item: item} do
    src = fixture_json("figgy_v3_manifest.json")
    dpul = "https://dpul.princeton.edu/catalog/9c1d2e3f"
    item = %{item | homepage: dpul, holding: "Mudd Manuscript Library"}

    m = Fork.build(src, item, [], [], @urls)

    # the source's own homepage isn't listed twice
    assert [%{"id" => ^dpul, "label" => label}, %{"id" => ours}] = m["homepage"]
    assert label == %{"en" => ["View at Mudd Manuscript Library"]}
    assert ours == @urls.homepage

    assert %{
             "label" => %{"en" => ["Held by"]},
             "value" => %{"none" => ["Mudd Manuscript Library"]}
           } in m[
             "metadata"
           ]

    # a page but no archive's name
    m = Fork.build(src, %{item | holding: nil}, [], [], @urls)
    assert [%{"label" => %{"en" => ["View at the holding institution"]}}, _] = m["homepage"]
  end

  test "license that isn't a rights URI goes to metadata", %{item: item} do
    src = %{
      "@id" => "x",
      "label" => "L",
      "license" => ["Public domain"],
      "sequences" => [%{"canvases" => []}]
    }

    m = Fork.build(src, item, [], [], @urls)
    refute Map.has_key?(m, "rights")

    assert %{"label" => %{"en" => ["License"]}, "value" => %{"none" => ["Public domain"]}} in m[
             "metadata"
           ]
  end

  test "Figgy ephemera metadata: vocabulary records become their labels", %{item: item} do
    term = %{
      "id" => %{"id" => "f975"},
      "internal_resource" => "EphemeraVocabulary",
      "label" => "Labor"
    }

    src = %{
      "@id" => "x",
      "label" => "L",
      "metadata" => [
        %{"label" => "Categories", "value" => [term]},
        # nothing readable: the entry is left out, not a crash
        %{"label" => "Opaque", "value" => [%{"id" => %{"id" => "y"}}]}
      ],
      "sequences" => [%{"canvases" => []}]
    }

    md = Fork.build(src, item, [], [], @urls)["metadata"]
    assert %{"label" => %{"none" => ["Categories"]}, "value" => %{"none" => ["Labor"]}} in md
    refute Enum.any?(md, &(&1["label"] == %{"none" => ["Opaque"]}))
  end

  test "v2 odd shapes: thumbnails as strings or v3 maps, no license, canvases without records",
       %{item: item} do
    src = %{
      "@id" => "x",
      "label" => "L",
      "license" => [%{"@id" => "not a string"}],
      "thumbnail" => ["https://img/t.jpg", %{"id" => "https://img/v3.jpg", "type" => "Image"}, 7],
      "sequences" => [
        %{"canvases" => [%{"@id" => "c0", "label" => "p1", "width" => 10, "height" => 20}]}
      ]
    }

    m = Fork.build(src, item, [], [], @urls)
    refute Map.has_key?(m, "rights")

    assert m["thumbnail"] == [
             %{"id" => "https://img/t.jpg", "type" => "Image"},
             %{"id" => "https://img/v3.jpg", "type" => "Image"}
           ]

    assert [c0] = m["items"]
    # no record for the canvas: an empty annotation page, and no text yet
    assert [%{"items" => []}] = c0["annotations"]
    refute Map.has_key?(c0, "rendering")
  end

  test "no source: canvases rebuilt from stored pages", %{
    item: item,
    records: records,
    pages: pages
  } do
    m = Fork.build(nil, item, pages, records, @urls)
    assert_valid_v3(m)
    assert m["label"] == %{"none" => [item.label]}
    assert [c0, _] = m["items"]

    assert hd(hd(c0["items"])["items"])["body"]["service"] == [
             %{
               "@id" => "https://iiif-cloud.princeton.edu/iiif/2/aa%2Fbb%2Fp1",
               "@type" => "ImageService2",
               "profile" => "http://iiif.io/api/image/2/level2.json"
             }
           ]

    assert [%{"items" => [_, _, _]}] = c0["annotations"]
  end

  test "v2_service picks the service type from context/profile" do
    assert Fork.v2_service(%{
             "@id" => "s",
             "@context" => "http://iiif.io/api/image/3/context.json"
           }) ==
             %{"id" => "s", "type" => "ImageService3"}

    assert Fork.v2_service(%{
             "@id" => "s",
             "profile" => "http://library.stanford.edu/iiif/image-api/1.1/compliance.html#level1"
           }) ==
             %{
               "@id" => "s",
               "@type" => "ImageService2",
               "profile" =>
                 "http://library.stanford.edu/iiif/image-api/1.1/compliance.html#level1"
             }

    assert Fork.v2_service(%{
             "@id" => "s",
             "@context" => "http://iiif.io/api/image/1/context.json"
           })["@type"] ==
             "ImageService1"
  end

  test "lang_map edge cases" do
    assert Fork.lang_map(nil) == nil
    assert Fork.lang_map("") == nil
    assert Fork.lang_map(1925) == %{"none" => ["1925"]}
    assert Fork.lang_map(%{"en" => "x"}) == %{"en" => ["x"]}
    assert Fork.lang_map([]) == nil
  end

  describe "search service" do
    @search %{v1: @base <> "/search/1", v2: @base <> "/search/2"}

    test "advertised once a page is read: version 2, and version 1 by its profile", %{
      item: item,
      pages: pages,
      records: records
    } do
      m = Fork.build(nil, item, pages, records, Map.put(@urls, :search, @search))

      assert m["service"] == [
               %{"id" => @search.v2, "type" => "SearchService2"},
               %{
                 "id" => @search.v1,
                 "type" => "SearchService1",
                 "profile" => "http://iiif.io/api/search/1/search"
               }
             ]
    end

    test "not before anything is read, nor without search links", %{
      item: item,
      pages: pages,
      records: records
    } do
      refute Map.has_key?(
               Fork.build(nil, item, pages, [], Map.put(@urls, :search, @search)),
               "service"
             )

      refute Map.has_key?(Fork.build(nil, item, pages, records, @urls), "service")
    end
  end

  describe "Annotations" do
    test "standalone page has a context; unfinished canvas is empty", %{records: [r0 | _]} do
      page = Annotations.annotation_page(@base, 0, r0, context: true)
      assert page["@context"] == "http://iiif.io/api/presentation/3/context.json"
      assert page["id"] == @base <> "/canvas/0/annotations.json"
      assert length(page["items"]) == 3

      assert Annotations.annotation_page(@base, 5, nil) ==
               %{
                 "id" => @base <> "/canvas/5/annotations.json",
                 "type" => "AnnotationPage",
                 "items" => []
               }
    end

    test "regions without area or text are skipped; no language → no language key" do
      r = %{
        "canvas_index" => 0,
        "languages" => [],
        "text" => "",
        "regions" => [
          %{"id" => "r0", "bbox" => [0, 0, 0, 10], "text" => "zero width"},
          %{"id" => "r1", "bbox" => [0, 0, 5, 5], "text" => nil}
        ]
      }

      assert Annotations.annotations(@base, r) == []

      [a] = Annotations.annotations(@base, %{r | "text" => "whole"})
      refute Map.has_key?(a["body"], "language")
    end

    test "W3C collection", %{records: records} do
      c = Annotations.collection("https://x/items/X/annotations.json", "OCR of X", @base, records)
      assert c["@context"] == "http://www.w3.org/ns/anno.jsonld"
      assert c["type"] == "AnnotationCollection"
      assert c["total"] == 4
      assert c["first"]["type"] == "AnnotationPage"
      assert c["first"]["partOf"] == c["id"]
      assert length(c["first"]["items"]) == 4
    end
  end
end
