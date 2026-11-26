defmodule OcrRunner.PageRouterTest do
  use ExUnit.Case, async: true
  alias OcrRunner.PageRouter

  defp a(over),
    do:
      Map.merge(%{scripts: [:latin], material: "printed", layout: "simple", has_text: true}, over)

  test "no text or image-only pages skip OCR" do
    assert {"none", _} = PageRouter.choose(a(%{has_text: false}))
    assert {"none", _} = PageRouter.choose(a(%{layout: "image_only"}))
  end

  test "script-specific routes" do
    assert {"genizah-v21b", _} =
             PageRouter.choose(a(%{scripts: [:hebrew], material: "manuscript_premodern"}))

    assert {"tesseract", _} = PageRouter.choose(a(%{scripts: [:hebrew]}))
    assert {"chandra-page", _} = PageRouter.choose(a(%{scripts: [:hebrew]}), :accurate)
    assert {"ovis", _} = PageRouter.choose(a(%{scripts: [:han, :kana], material: "woodblock"}))

    assert {"lighton4b", _} =
             PageRouter.choose(a(%{scripts: [:arabic], material: "manuscript_premodern"}))

    assert {"qwen35-4b>chandra", _} = PageRouter.choose(a(%{scripts: [:arabic]}))
    # typewritten / modern handwriting Arabic script is not a manuscript
    assert {"qwen35-4b>chandra", _} =
             PageRouter.choose(a(%{scripts: [:arabic], material: "handwritten_modern"}))
  end

  test "Latin-script material and layout routes" do
    assert {"nemotron-page", _} = PageRouter.choose(a(%{}))
    # printed pages go to Nemotron whole-page regardless of the (noisy) layout label
    assert {"nemotron-page", _} = PageRouter.choose(a(%{layout: "complex"}))
    assert {"chandra-page", _} = PageRouter.choose(a(%{}), :accurate)
    assert {"lighton4b", _} = PageRouter.choose(a(%{layout: "table_or_toc"}))

    for m <- ~w(typewritten handwritten_modern mixed_form manuscript_premodern),
        do: assert({"lighton4b", _} = PageRouter.choose(a(%{material: m})))

    assert {"lighton4b", "fallback"} = PageRouter.choose(a(%{material: "none"}))
  end

  test "catalog-language scripts win over the classifier" do
    assert PageRouter.resolve_scripts([:arabic], ["latin"]) == [:arabic]
    assert PageRouter.resolve_scripts(nil, ["cyrillic", "none"]) == [:cyrillic]
    assert PageRouter.resolve_scripts([], ["greek"]) == [:greek]
  end

  test "every routed pipeline exists" do
    for p <-
          ~w(none genizah-v21b genizah-v22a ovis lighton4b qwen35-4b>chandra nemotron nemotron-page),
        do: assert(Map.has_key?(OcrRunner.Models.pipelines(), p), p)
  end

  test "region_url applies IIIF rotation after cropping" do
    assert OcrRunner.IIIF.region_url("svc", [0, 0, 100, 50], 1600, 180) ==
             "svc/0,0,100,50/full/180/default.jpg"

    assert OcrRunner.IIIF.region_url("svc", [0, 0, 100, 50]) =~ "/0/default.jpg"
  end
end
