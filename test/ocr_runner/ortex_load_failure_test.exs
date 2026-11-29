defmodule OcrRunner.OrtexLoadFailureTest do
  @moduledoc """
  The in-process models report a missing or unloadable ONNX file as an error
  tuple instead of crashing their caller. Sync: it swaps the models' paths
  and drops their node-wide cache, so nothing else may run meanwhile.
  """
  use ExUnit.Case, async: false

  alias OcrRunner.{LayoutModel, RouterModel, ScriptModel}

  @jpeg StbImage.new(:binary.copy(<<255, 255, 255>>, 32 * 32), {32, 32, 3})
        |> StbImage.to_binary(:jpg)

  setup do
    # the decoding specs stay cached; only the models are reloaded
    RouterModel.spec()
    ScriptModel.spec()

    dir = Path.join(System.tmp_dir!(), "no_models_#{System.unique_integer([:positive])}")

    saved =
      for k <- [:data_root, :script_onnx, :layout_onnx],
          do: {k, Application.get_env(:ocr_runner, k)}

    Application.put_env(:ocr_runner, :data_root, dir)
    Application.put_env(:ocr_runner, :script_onnx, Path.join(dir, "script.onnx"))
    Application.put_env(:ocr_runner, :layout_onnx, Path.join(dir, "layout.onnx"))
    erase_models()

    on_exit(fn ->
      for {k, v} <- saved,
          do:
            if(v,
              do: Application.put_env(:ocr_runner, k, v),
              else: Application.delete_env(:ocr_runner, k)
            )

      erase_models()
    end)
  end

  defp erase_models,
    do: Enum.each([RouterModel, ScriptModel, LayoutModel], &:persistent_term.erase/1)

  test "page classifier" do
    assert {:error, {:router_model, _}} = RouterModel.raw(@jpeg)
  end

  test "script model" do
    assert {:error, {:script_model, _}} = ScriptModel.raw(@jpeg)
  end

  test "layout model" do
    assert {:error, {:layout_model, _}} = LayoutModel.detect(@jpeg)
  end
end
