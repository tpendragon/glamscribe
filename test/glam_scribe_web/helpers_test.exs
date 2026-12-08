defmodule GlamScribeWeb.HelpersTest do
  use ExUnit.Case, async: true

  alias GlamScribeWeb.{Isolation, PipelineVisibility, UI}

  describe "UI formatting" do
    test "missing values show a dash" do
      assert UI.secs(nil) == "—"
      assert UI.secs(1500) == "1.5s"
      assert UI.date(nil) == "—"
      assert UI.date(~N[2026-01-02 03:04:05]) == "2026-01-02 03:04"
    end

    test "lang_for/1 only for the languages the page styles" do
      assert UI.lang_for(nil) == nil
      assert UI.lang_for("ar_print") == "ar"
      assert UI.lang_for("el_print") == nil
    end

    test "bbox/1 defaults for regions without one" do
      assert UI.bbox(%{"bbox" => [1, 2, 3, 4]}) == [1, 2, 3, 4]
      assert UI.bbox(%{}) == [0, 0, 0, 0]
    end
  end

  test "Telemetry.metrics/0 lists the LiveDashboard metrics" do
    names = Enum.map(GlamScribeWeb.Telemetry.metrics(), & &1.name)
    assert [:phoenix, :endpoint, :stop, :duration] in names
    assert [:glam_scribe, :repo, :query, :total_time] in names
  end

  test "Isolation.headers/0 makes the page cross-origin isolated" do
    assert Isolation.headers() == %{
             "cross-origin-opener-policy" => "same-origin",
             "cross-origin-embedder-policy" => "credentialless"
           }
  end

  describe "PipelineVisibility" do
    test "no pipeline at all may be named" do
      assert PipelineVisibility.public?(nil)
    end

    test "volunteer-prefixed names are judged by the pipeline" do
      assert PipelineVisibility.browser?("volunteer:browser-old")
      assert PipelineVisibility.public?("volunteer:browser-old")
      refute PipelineVisibility.browser?("volunteer:chandra-page")
    end

    test "names for people: the model's name, or a neutral label the public may see" do
      assert PipelineVisibility.name(nil, nil) == nil

      assert PipelineVisibility.name("volunteer:browser-lighton3-1b", nil) ==
               "LightOnOCR-3 1B in the browser"

      assert PipelineVisibility.name("volunteer:chandra-page", nil) == "another model"
      assert PipelineVisibility.label("chandra-page", nil) == "another model"
    end
  end
end
