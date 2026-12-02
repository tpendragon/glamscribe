defmodule GlamScribe.ScriptModelParityTest do
  # The crop script model through Ortex against the Python/onnxruntime decisions
  # (router/script_reference.py -> browser_worker/results/script_python.json).
  use ExUnit.Case, async: true
  alias GlamScribe.ScriptModel

  @ref Path.expand("../../browser_worker/results/script_python.json", __DIR__)
  @images Path.expand("../../evals/images", __DIR__)

  # ~16 s: `mix test --include parity`
  @tag :parity
  @tag timeout: 300_000
  test "Elixir decisions match the Python reference on the eval pages" do
    if ScriptModel.available?() and File.exists?(@ref) do
      ref = @ref |> File.read!() |> Jason.decode!()
      spec = ScriptModel.spec()

      diffs =
        for r <- ref,
            {:ok, w} = ScriptModel.raw(File.read!(Path.join(@images, r["page"] <> ".jpg"))),
            e = ScriptModel.aggregate(w["script"], w["orientation"], spec),
            e["scripts"] != r["router_scripts"] or e["rotate"] != r["rotate"],
            do: {r["page"], r["router_scripts"], r["shares"], e["scripts"], e["shares"]}

      # image resizing differs slightly (stb vs PIL): allow near-ties to flip
      assert length(diffs) <= 2, inspect(diffs, pretty: true)
    end
  end

  @browser Path.expand("../../browser_worker/results/script_browser_wasm.json", __DIR__)

  test "a browser's raw window outputs, voted here, give the reference decisions" do
    if File.exists?(@browser) and File.exists?(@ref) do
      ref = @ref |> File.read!() |> Jason.decode!() |> Map.new(&{&1["page"], &1})
      spec = ScriptModel.spec()

      diffs =
        for b <- (@browser |> File.read!() |> Jason.decode!())["results"],
            r = ref[b["page"]],
            e = ScriptModel.aggregate(b["script"], b["orientation"], spec),
            e["scripts"] != r["router_scripts"] or e["rotate"] != r["rotate"],
            do: {b["page"], r["router_scripts"], e["scripts"], e["shares"]}

      # canvas vs PIL resizing: near-ties may flip
      assert length(diffs) <= 2, inspect(diffs, pretty: true)
    end
  end
end
