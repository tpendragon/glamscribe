defmodule GlamScribe.GeminiTest do
  use ExUnit.Case, async: false
  alias GlamScribe.Gemini

  setup do
    path =
      Path.join(System.tmp_dir!(), "gemini_ledger_#{System.unique_integer([:positive])}.jsonl")

    Application.put_env(:glam_scribe, :gemini_ledger, path)

    on_exit(fn ->
      File.rm(path)
      Application.delete_env(:glam_scribe, :gemini_ledger)
      Application.delete_env(:glam_scribe, :gemini_budget_usd)
    end)

    %{path: path}
  end

  test "cost counts thinking tokens as output" do
    usage = %{
      "promptTokenCount" => 1_000_000,
      "candidatesTokenCount" => 500_000,
      "thoughtsTokenCount" => 500_000
    }

    assert_in_delta Gemini.cost(usage, %{input: 2.0, output: 10.0}), 12.0, 1.0e-9
    assert Gemini.cost(%{}) == 0.0
  end

  test "spent sums the ledger; empty when missing", %{path: path} do
    assert Gemini.spent() == 0.0
    File.write!(path, ~s({"usd":1.25}\n{"usd":0.5}\n))
    assert_in_delta Gemini.spent(), 1.75, 1.0e-9
  end

  test "refuses to call the API once the budget is reached", %{path: path} do
    Application.put_env(:glam_scribe, :gemini_budget_usd, 1.0)
    File.write!(path, ~s({"usd":1.0}\n))
    assert {:error, :budget_exceeded} = Gemini.generate("img", "prompt", model: "gemini-4-argon")
  end

  test "Gemini is disabled unless a budget is configured" do
    Application.delete_env(:glam_scribe, :gemini_budget_usd)

    if System.get_env("GEMINI_BUDGET_USD") in [nil, ""] do
      assert Gemini.budget_usd() == 0.0
      assert {:error, :budget_exceeded} = Gemini.generate("img", "p", model: "gemini-4-argon")
    end
  end

  test "gemini-argon model is registered as a page-mode frontier reader" do
    spec = GlamScribe.Models.get("gemini-argon")
    assert spec.backend == :gemini and spec.mode == :page
  end

  test "media resolution is set on the image part (the only form Gemini 4 honors)" do
    assert Gemini.image_part("x", :ultra_high).mediaResolution == %{
             level: "MEDIA_RESOLUTION_ULTRA_HIGH"
           }

    refute Map.has_key?(Gemini.image_part("x", nil), :mediaResolution)
  end

  test "hi-res frontier spec sends large page images with the precise prompt" do
    spec = GlamScribe.Models.get("gemini-argon-hires")
    assert spec.media_resolution == :ultra_high and spec.crop_max == 3000
    assert spec.prompt =~ "Do NOT convert traditional Chinese"
  end

  test "neon spec carries its own (higher) prices for the spend guard" do
    assert GlamScribe.Models.get("gemini-neon-hires").prices == %{input: 3.0, output: 15.0}
  end

  test "thinking level maps to thinkingConfig (Gemini 4 rejects budgets)" do
    assert Gemini.maybe_thinking_level(%{}, "LOW") == %{thinkingConfig: %{thinkingLevel: "LOW"}}
    assert Gemini.maybe_thinking_level(%{x: 1}, nil) == %{x: 1}
  end
end
