defmodule OcrRunner.PipelineInfoConfigTest do
  # changes the configured pipelines, so not async
  use ExUnit.Case, async: false
  alias OcrRunner.PipelineInfo

  test "a runtime whose models aren't configured on this node is left out, not a crash" do
    OcrRunner.TestEnv.put_env(:pipelines, %{"tesseract" => ["no-such-model"]})

    assert PipelineInfo.get("tesseract").configured == []
  end
end
