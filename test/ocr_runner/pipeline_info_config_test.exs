defmodule OcrRunner.PipelineInfoConfigTest do
  # changes the configured pipelines, so not async
  use ExUnit.Case, async: false
  alias OcrRunner.PipelineInfo

  test "a runtime whose models aren't configured on this node is left out, not a crash" do
    prev = Application.get_env(:ocr_runner, :pipelines)
    Application.put_env(:ocr_runner, :pipelines, %{"tesseract" => ["no-such-model"]})

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ocr_runner, :pipelines, prev),
        else: Application.delete_env(:ocr_runner, :pipelines)
    end)

    assert PipelineInfo.get("tesseract").configured == []
  end
end
