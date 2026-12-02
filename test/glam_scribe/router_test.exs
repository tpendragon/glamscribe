defmodule GlamScribe.RouterTest do
  use ExUnit.Case, async: true
  alias GlamScribe.Router

  defp manifest(md, vd \\ nil), do: %{metadata: md, viewing_direction: vd}

  test "items are routed per page; the catalog language gives scripts and direction" do
    assert %{pipeline: "auto", expected_scripts: [:hebrew], direction: "rtl"} =
             Router.route_item(manifest(%{"Language" => "Hebrew"}))

    assert %{pipeline: "auto", expected_scripts: nil, direction: "ltr"} =
             Router.route_item(manifest(%{"Type" => "Map"}))

    assert Router.route_item(manifest(%{"language" => "English"})).direction == "ltr"
  end

  test "CJK reads in vertical columns whatever the viewing direction" do
    for vd <- [nil, "left-to-right", "right-to-left"] do
      assert Router.route_item(manifest(%{"Language" => "Chinese"}, vd)).direction ==
               "vertical_rtl"
    end
  end
end
