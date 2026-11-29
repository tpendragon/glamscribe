defmodule OcrRunner.LayoutTest do
  # the last test swaps the configured detector
  use ExUnit.Case, async: false

  alias OcrRunner.{FakeLayout, Layout}

  test "detect/2 hands the image and its reading-order options to the detector" do
    FakeLayout.put(fn image, opts -> {:ok, {image, opts}} end)

    assert {:ok, {"img", [direction: "rtl"]}} =
             Layout.detect("img", direction: "rtl", ignored: true)

    assert Layout.available?()
  end

  test "the default detector is the in-process ONNX model" do
    OcrRunner.TestEnv.delete_env(:layout_detector)

    assert Layout.available?() == OcrRunner.LayoutModel.available?()
    # undecodable input fails in OcrRunner.LayoutModel before any model use
    assert {:error, _} = Layout.detect("not an image", direction: "ltr")
  end
end
