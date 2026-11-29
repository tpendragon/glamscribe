defmodule OcrRunner.RouterTest do
  # sets :route_rules, so not async
  use ExUnit.Case, async: false
  alias OcrRunner.Router

  setup do
    on_exit(fn -> Application.delete_env(:ocr_runner, :route_rules) end)
  end

  defp manifest(md, vd \\ nil), do: %{metadata: md, viewing_direction: vd}

  test "per-page routing unless a rule picks a fixed pipeline" do
    assert %{pipeline: "auto", expected_scripts: [:hebrew], direction: "rtl"} =
             Router.route_item(manifest(%{"Language" => "Hebrew"}))

    Application.put_env(:ocr_runner, :route_rules, [
      # scripts are nil when the record has no language
      {fn %{scripts: s} -> :hebrew in List.wrap(s) end, "genizah-v21b"},
      {fn %{type: t} -> t =~ "map" end, "none"}
    ])

    assert Router.route_item(manifest(%{"Language" => "Hebrew"})).pipeline == "genizah-v21b"
    assert Router.route_item(manifest(%{"Type" => "Map"})).pipeline == "none"
    assert Router.route_item(manifest(%{"language" => "English"})).pipeline == "auto"
  end
end
