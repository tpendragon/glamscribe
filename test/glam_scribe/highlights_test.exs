defmodule GlamScribe.HighlightsTest do
  @moduledoc "The curated highlights: well-formed, linkable, grouped by institution."
  use ExUnit.Case, async: true

  alias GlamScribe.Highlights

  test "every highlight has a unique, URL-safe slug and a real institution" do
    all = Highlights.all()
    assert length(all) > 10

    slugs = Enum.map(all, & &1.slug)
    assert slugs == Enum.uniq(slugs)

    domains = MapSet.new(Highlights.institutions(), & &1.domain)

    for h <- all do
      assert h.slug =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/, h.slug
      assert h.domain in domains, h.domain
      assert h.page > 0
      assert h.source in [:none, :weaker, :has]
      assert String.starts_with?(h.image, "https://")
      assert String.trim(h.excerpt) != ""
      # pipelines are ones the models page knows
      assert GlamScribe.PipelineInfo.get(h.pipeline).name != h.pipeline, h.pipeline
    end
  end

  test "the copy has no emoji" do
    for h <- Highlights.all(), field <- [h.title, h.byline, h.why, h.reading] do
      refute field =~ ~r/[\x{1F300}-\x{1FAFF}\x{2600}-\x{27BF}]/u, field
    end
  end

  test "all/0 keeps each institution's highlights together, in the institutions' order" do
    order = Enum.map(Highlights.institutions(), & &1.domain)
    seen = Highlights.all() |> Enum.map(& &1.domain) |> Enum.dedup()
    assert seen == order
  end

  test "institutions count their highlights" do
    for inst <- Highlights.institutions() do
      assert inst.count == length(Highlights.for_institution(inst.domain))
      assert inst.count > 0
      assert Highlights.institution(inst.domain) == inst
    end

    assert Highlights.institution("nowhere.example") == nil
  end

  test "get/1 finds a highlight by slug" do
    h = hd(Highlights.all())
    assert Highlights.get(h.slug) == h
    assert Highlights.get("no-such-highlight") == nil
  end

  test "image URLs fit a box, or use fixed sizes where the server needs them" do
    fitted = Enum.find(Highlights.all(), &is_nil(&1.sizes))
    assert Highlights.thumb_url(fitted) == fitted.image <> "/full/!480,640/0/default.jpg"
    assert Highlights.large_url(fitted) == fitted.image <> "/full/!1000,1300/0/default.jpg"

    %{sizes: {thumb, large}} = fixed = Enum.find(Highlights.all(), & &1.sizes)
    assert Highlights.thumb_url(fixed) == "#{fixed.image}/full/#{thumb}/0/default.jpg"
    assert Highlights.large_url(fixed) == "#{fixed.image}/full/#{large}/0/default.jpg"
  end
end
