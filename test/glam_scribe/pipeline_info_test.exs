defmodule GlamScribe.PipelineInfoTest do
  use ExUnit.Case, async: true
  alias GlamScribe.{PipelineInfo, RoutingPolicy}

  test "every pipeline the router can pick is described" do
    routable =
      RoutingPolicy.cells()
      |> Enum.flat_map(&[&1.default["accurate"], &1.default["volunteer"]])
      |> Kernel.++(Map.keys(RoutingPolicy.measured_by()))
      |> Kernel.++(GlamScribe.Models.browser_pipelines())
      |> Enum.uniq()

    for p <- routable do
      assert p in PipelineInfo.ids(), "#{p} missing from PipelineInfo.ids/0"
      i = PipelineInfo.get(p)
      assert i.name != p and i.source != "" and i.reads != "", p
    end
  end

  test "short labels, tooltips and anchors" do
    assert PipelineInfo.short("nemotron-page") == "Nemotron Parse"
    assert PipelineInfo.tooltip("nemotron-page") =~ "NVIDIA Nemotron 3.5 Parse · NVIDIA · 0.63B"
    assert PipelineInfo.anchor("qwen35-4b>chandra") == "model-qwen35-4b-chandra"
    # unknown pipelines still render
    assert PipelineInfo.short("some-new-thing") == "some-new-thing"
  end

  test "configured runtime model ids come from GlamScribe.Models" do
    [%{runtime: "nemotron", models: [m]}] = PipelineInfo.get("nemotron-page").configured
    assert m =~ "Nemotron"
  end
end
