defmodule GlamScribe.ScriptsTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Scripts

  test "parses known names, drops unknown and none" do
    assert Scripts.parse(["latin", "hebrew", "klingon", "none"]) == [:latin, :hebrew]
    assert Scripts.parse([:han, "kana"]) == [:han, :kana]
    assert Scripts.parse(nil) == []
  end

  test "covers every script class the router model can emit" do
    spec =
      Path.expand("../../router/model/labels.json", __DIR__) |> File.read!() |> Jason.decode!()

    classes = hd(spec["outputs"])["classes"] -- ["none"]
    assert Scripts.parse(classes) |> length() == length(classes)
  end

  test "page hints from stored item routes use the allowlist" do
    item = %GlamScribe.Library.Item{
      route: %{"expected_scripts" => ["latin", "bogus"], "direction" => "ltr"}
    }

    assert GlamScribe.Router.page_hints(item).expected_scripts == [:latin]
  end
end
