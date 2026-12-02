defmodule GlamScribe.OrtexLoadFailureTest do
  @moduledoc """
  The in-process models report a missing or unloadable ONNX file as an error
  tuple instead of crashing their caller. Sync: it swaps the models' paths
  and drops their node-wide cache, so nothing else may run meanwhile.
  """
  use ExUnit.Case, async: false

  alias GlamScribe.{LayoutModel, RouterModel, ScriptModel}

  @jpeg StbImage.new(:binary.copy(<<255, 255, 255>>, 32 * 32), {32, 32, 3})
        |> StbImage.to_binary(:jpg)

  setup do
    # the decoding specs stay cached; only the models are reloaded
    RouterModel.spec()
    ScriptModel.spec()

    dir = Path.join(System.tmp_dir!(), "no_models_#{System.unique_integer([:positive])}")

    GlamScribe.TestEnv.put_env(:data_root, dir)
    GlamScribe.TestEnv.put_env(:script_onnx, Path.join(dir, "script.onnx"))
    GlamScribe.TestEnv.put_env(:layout_onnx, Path.join(dir, "layout.onnx"))
    erase_models()
    on_exit(&erase_models/0)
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
