defmodule OcrRunner.ScriptModelParityTest do
  # The crop script model through Ortex against the Python/onnxruntime decisions
  # (router/script_reference.py -> browser_worker/results/script_python.json).
  use ExUnit.Case, async: true
  alias OcrRunner.ScriptModel

  @ref Path.expand("../../browser_worker/results/script_python.json", __DIR__)
  @images Path.expand("../../evals/images", __DIR__)

  @tag timeout: 300_000
  test "Elixir decisions match the Python reference on the eval pages" do
    if ScriptModel.available?() and File.exists?(@ref) do
      ref = @ref |> File.read!() |> Jason.decode!()

      diffs =
        for r <- ref,
            {:ok, e} = ScriptModel.classify(File.read!(Path.join(@images, r["page"] <> ".jpg"))),
            e["scripts"] != r["router_scripts"] or e["rotate"] != r["rotate"],
            do: {r["page"], r["router_scripts"], r["shares"], e["scripts"], e["shares"]}

      # image resizing differs slightly (stb vs PIL): allow near-ties to flip
      assert length(diffs) <= 2, inspect(diffs, pretty: true)
    end
  end
end
