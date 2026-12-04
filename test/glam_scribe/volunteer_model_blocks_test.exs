defmodule GlamScribe.VolunteerModelBlocksTest do
  @moduledoc """
  A whole-page reading whose model reports its blocks (Chandra's HTML): the
  raw output is kept, the blocks are placed on the page next to the layout
  model's boxes, and the IIIF annotations use the model's boxes only.
  """
  use GlamScribe.DataCase, async: true

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{Dataset, Repo, Volunteer}
  alias GlamScribe.IIIF.Annotations
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Contribution

  @chandra "browser-chandra2"
  @html ~s|<div data-bbox="100 50 900 100" data-label="Page-Header"><p>( 18 )</p></div>| <>
          ~s|<div data-bbox="100 120 900 500" data-label="Text"><p>It was a dark<br/>night.</p></div>| <>
          ~s|<div data-bbox="100 520 900 900" data-label="Image"><img alt="a ship"/>A ship.</div>|

  # the layout model's boxes, as a browser sends them with a whole-page read
  @layout [
    %{
      "bbox" => [0, 0, 2000, 3000],
      "label" => "page",
      "order" => -1,
      "model" => @chandra,
      "tier" => 1
    },
    %{"bbox" => [200, 360, 1800, 1500], "label" => "text", "order" => 0, "score" => 0.9},
    %{
      "bbox" => [200, 1560, 1800, 2700],
      "label" => "image",
      "order" => 1,
      "score" => 0.8,
      "source" => "model"
    }
  ]

  defp page!(pipeline, rotate \\ 0) do
    item = item!(id: "item-b#{System.unique_integer([:positive])}", pages: 0)

    Repo.insert!(%Page{
      item_id: item.id,
      canvas_index: 0,
      image_service: "https://iiif.example.org/b",
      width: 2000,
      height: 3000,
      status: "offered",
      route: %{"pipeline" => pipeline, "rotate" => rotate}
    })
  end

  defp read!(page, text, regions) do
    pipeline = page.route["pipeline"]
    {:ok, _} = Volunteer.lease("ann", pipelines: [pipeline], item_id: page.item_id)

    {:ok, c} =
      Volunteer.submit("ann", page.id, %{
        "text" => text,
        "pipeline" => pipeline,
        "regions" => regions,
        "provenance" => %{"runtime" => "test"}
      })

    {c, Repo.get!(Page, page.id)}
  end

  test "Chandra's blocks are placed on the page, its raw HTML kept" do
    {c, page} = read!(page!(@chandra), @html, @layout)

    assert c.status == "accepted"
    assert Contribution.raw(Repo.reload!(c)) == @html
    # (a picture's description isn't text)
    assert page.text == "( 18 )\n\nIt was a dark\nnight."

    {model, layout} = Enum.split_with(page.regions, &(&1["source"] == "model"))

    # the layout model's boxes are kept (a worker can't mark its own as the model's)
    assert length(layout) == 3 and Enum.all?(layout, &is_nil(&1["text"]))

    assert [
             %{
               "bbox" => [200, 150, 1800, 300],
               "label" => "header",
               "raw_label" => "Page-Header",
               "text" => "( 18 )",
               "order" => 0,
               "model" => @chandra
             },
             %{
               "bbox" => [200, 360, 1800, 1500],
               "label" => "text",
               "text" => "It was a dark\nnight."
             },
             %{"bbox" => [200, 1560, 1800, 2700], "label" => "image", "text" => nil}
           ] = model

    # IIIF: one annotation per block with text, on the model's box
    record = Dataset.record(Repo.get!(Item, page.item_id), page)
    base = "https://glamscribe.example/iiif/items/#{page.item_id}"
    targets = base |> Annotations.annotations(record) |> Enum.map(& &1["target"])
    canvas = Annotations.canvas_id(base, 0)
    assert targets == ["#{canvas}#xywh=200,150,1600,150", "#{canvas}#xywh=200,360,1600,1140"]

    # both layouts stay in the published record
    assert length(record["regions"]) == 6
  end

  test "a page read turned upright gets its boxes turned back" do
    # lying on its side (rotate 90): read turned 270, the read image's left
    # half is the page's top half
    html = ~s|<div data-bbox="0 0 500 1000" data-label="Text"><p>Sideways.</p></div>|
    {_c, page} = read!(page!(@chandra, 90), html, [])
    assert [%{"bbox" => [0, 0, 2000, 1500], "source" => "model"}] = page.regions
  end

  test "LightOn read with grounding: its blocks are placed, its box lines left out of the text" do
    raw =
      "![title](100,50,900,100) # Chapter I\n\n![text](100,120,900,500) It was a dark night.\n\n" <>
        "![image](100,520,900,900) A ship at sea.\n\n![page_number](450,950,550,980) 12"

    {c, page} = read!(page!("browser-lighton3-1b"), raw, [])

    assert c.text == "# Chapter I\n\nIt was a dark night.\n\n12"
    assert Contribution.raw(Repo.reload!(c)) == raw

    assert [
             %{"label" => "title", "bbox" => [200, 150, 1800, 300], "text" => "# Chapter I"},
             %{"label" => "text", "text" => "It was a dark night."},
             %{"label" => "image", "text" => nil},
             %{"label" => "page_number", "text" => "12", "source" => "model"}
           ] = page.regions
  end

  test "a model without blocks keeps the layout boxes, and no raw copy of unchanged text" do
    {c, page} = read!(page!("browser-lighton3-1b"), "Plain text.", @layout)

    assert c.raw_gz == nil and Contribution.raw(c) == "Plain text."
    assert length(page.regions) == 3
    refute Enum.any?(page.regions, &Map.has_key?(&1, "source"))

    # a whole-page reading: one annotation on the whole canvas, no layout boxes
    record = Dataset.record(Repo.get!(Item, page.item_id), page)
    assert [%{"target" => target}] = Annotations.annotations("https://x/iiif/items/i", record)
    refute target =~ "xywh"
  end

  test "blocks need the page's size; bad boxes are skipped" do
    page = page!(@chandra)
    assert GlamScribe.ModelBlocks.regions(@chandra, @html, %{page | width: nil}) == []

    bad =
      ~s|<div data-bbox="10 20 30" data-label="Text">x</div>| <>
        ~s|<div data-bbox="50 50 40 60" data-label="Text">y</div>| <>
        ~s|<div data-bbox="a b c d" data-label="Text">z</div>| <>
        ~s|<div data-bbox="0.5 1.5 999.5 1200" data-label="Mystery"><p></p></div>| <>
        ~s|<div data-bbox="0,0,10,10">no label</div>|

    assert [
             %{box: [0.5, 1.5, 999.5, 1000], label: "Mystery", text: nil},
             %{box: [0, 0, 10, 10], label: nil, text: "no label"}
           ] = GlamScribe.ModelBlocks.chandra(bad)

    assert [
             %{"label" => "text", "raw_label" => "Mystery"},
             %{"label" => "text", "raw_label" => nil}
           ] =
             GlamScribe.ModelBlocks.regions(@chandra, bad, page)

    # other models report no blocks
    assert GlamScribe.ModelBlocks.regions("browser-kraken-ppocr", @html, page) == []

    # LightOn: a box with its corners the wrong way round is skipped; one
    # ending the reading has no text
    assert [%{label: "footer", text: nil}] =
             GlamScribe.ModelBlocks.lighton(
               "![text](500,10,400,20) gone\n![footer](1,950,999,990)"
             )

    assert GlamScribe.ModelBlocks.lighton_text("![text](1,2,3,4) kept\n![footer](1,950,999,990)") ==
             "kept"

    # an unknown rotation counts as upright
    assert GlamScribe.ModelBlocks.to_page([0, 0, 1000, 1000], 20, 30, 45) == [0, 0, 20, 30]
  end
end
