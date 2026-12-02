defmodule GlamScribe.PipelineInfoConfigTest do
  # changes the configured pipelines, so not async
  use ExUnit.Case, async: false
  alias GlamScribe.PipelineInfo

  test "a runtime whose models aren't configured on this node is left out, not a crash" do
    GlamScribe.TestEnv.put_env(:pipelines, %{"tesseract" => ["no-such-model"]})

    assert PipelineInfo.get("tesseract").configured == []
  end
end
