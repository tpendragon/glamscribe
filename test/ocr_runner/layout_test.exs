defmodule OcrRunner.LayoutTest do
  use ExUnit.Case, async: false

  alias OcrRunner.Layout

  setup do
    prev =
      {Application.get_env(:ocr_runner, :layout_backend),
       Application.get_env(:ocr_runner, :layout_onnx)}

    on_exit(fn ->
      {backend, onnx} = prev
      restore(:layout_backend, backend)
      restore(:layout_onnx, onnx)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:ocr_runner, key)
  defp restore(key, value), do: Application.put_env(:ocr_runner, key, value)

  describe "backend/0" do
    test "uses the configured backend" do
      Application.put_env(:ocr_runner, :layout_backend, :http)
      assert Layout.backend() == :http
      Application.put_env(:ocr_runner, :layout_backend, :ortex)
      assert Layout.backend() == :ortex
    end

    test "unset, picks :ortex only when the ONNX file exists" do
      Application.delete_env(:ocr_runner, :layout_backend)
      Application.put_env(:ocr_runner, :layout_onnx, "/nonexistent/pp_doclayout_v3.onnx")
      assert Layout.backend() == :http

      Application.put_env(:ocr_runner, :layout_onnx, __ENV__.file)
      assert Layout.backend() == :ortex
    end
  end

  test "the :ortex backend runs in-process (no HTTP call)" do
    Application.put_env(:ocr_runner, :layout_backend, :ortex)
    # undecodable input fails in OcrRunner.LayoutModel before any model or network use
    assert {:error, _} = Layout.detect("not an image", direction: "ltr")
  end
end
