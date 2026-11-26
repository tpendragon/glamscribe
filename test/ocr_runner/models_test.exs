defmodule OcrRunner.ModelsTest do
  # mutates :ocr_runner application env
  use ExUnit.Case, async: false

  alias OcrRunner.Models

  setup do
    prev =
      {Application.get_env(:ocr_runner, :models), Application.get_env(:ocr_runner, :pipelines)}

    on_exit(fn ->
      {m, p} = prev
      restore(:models, m)
      restore(:pipelines, p)
    end)
  end

  defp restore(k, nil), do: Application.delete_env(:ocr_runner, k)
  defp restore(k, v), do: Application.put_env(:ocr_runner, k, v)

  test "every pipeline references existing models" do
    for {name, tiers} <- Models.pipelines() do
      # "auto" (routed) and "none" (layout only) are handled by PageProcessor
      if name not in ["auto", "auto-accurate", "none"],
        do: assert(tiers != [], "pipeline #{name} is empty")

      for t <- tiers do
        assert Map.has_key?(Models.all(), t), "pipeline #{name} references unknown model #{t}"
      end

      assert Enum.map(Models.pipeline(name), & &1.name) == tiers
    end
  end

  test "every model spec is well formed" do
    for {key, spec} <- Models.all() do
      assert spec.name == key
      assert spec.backend in [:ollama, :openai, :gemini], key
      assert spec.mode in [:page, :region], key
      assert is_binary(spec.model), key
      assert is_binary(spec.prompt), key
      assert spec[:postprocess] in [nil, :html, :nemotron, :lighton], key

      if spec[:model_for], do: assert(Map.has_key?(spec.model_for, :default), key)

      if t = spec[:confidence_threshold],
        do: assert(is_number(t) and t > 0 and t < 1, key)
    end
  end

  test "pipeline/1 and get/1 raise on unknown names" do
    assert_raise ArgumentError, ~r/unknown pipeline/, fn -> Models.pipeline("nope") end
    assert_raise ArgumentError, ~r/unknown model/, fn -> Models.get("nope") end
  end

  test "multi-tier pipelines escalate in the declared order" do
    assert Enum.map(Models.pipeline("qwen35-2b>4b>chandra"), & &1.name) ==
             ["qwen35-2b", "qwen35-4b", "chandra2"]
  end

  test "prompt/2 picks task prompts and falls back to the generic prompt" do
    glm = Models.get("glm-ocr")
    assert Models.prompt(glm, :table) == "Table Recognition:"
    assert Models.prompt(glm, :formula) == "Formula Recognition:"
    assert Models.prompt(glm, :text) == "Text Recognition:"

    qwen = Models.get("qwen35-4b")
    assert Models.prompt(qwen, :table) =~ "Markdown tables"
    assert Models.prompt(qwen, :text) == qwen.prompt
    assert Models.prompt(qwen, :formula) == qwen.prompt

    chandra = Models.get("chandra2")
    assert Models.prompt(chandra, :table) == chandra.prompt
    assert chandra.prompt != ""
  end

  test "runtime model overrides merge into the base spec" do
    Application.put_env(:ocr_runner, :models, %{
      "glm-ocr" => %{url: "http://cloud.invalid", backend: :openai},
      "new-model" => %{
        name: "new-model",
        backend: :openai,
        model: "x",
        mode: :region,
        prompt: "p"
      }
    })

    glm = Models.get("glm-ocr")
    assert glm.url == "http://cloud.invalid"
    assert glm.backend == :openai
    # untouched keys survive
    assert glm.prompt == "Text Recognition:"
    assert glm.prompts.table == "Table Recognition:"
    assert Models.get("new-model").prompt == "p"
    assert Map.has_key?(Models.all(), "qwen35-4b")
  end

  test "runtime pipeline overrides add or replace pipelines" do
    Application.put_env(:ocr_runner, :pipelines, %{
      "custom" => ["glm-ocr", "qwen35-9b"],
      "glm" => ["qwen35-2b"]
    })

    assert Enum.map(Models.pipeline("custom"), & &1.name) == ["glm-ocr", "qwen35-9b"]
    assert Enum.map(Models.pipeline("glm"), & &1.name) == ["qwen35-2b"]
    assert Map.has_key?(Models.pipelines(), "chandra")
  end

  test "a pipeline override referencing an unknown model raises when resolved" do
    Application.put_env(:ocr_runner, :pipelines, %{"broken" => ["missing"]})
    assert_raise ArgumentError, ~r/unknown model missing/, fn -> Models.pipeline("broken") end
  end

  test "llama.cpp GLM-OCR mirrors the Ollama spec over the OpenAI-compatible backend" do
    a = Models.get("glm-ocr")
    b = Models.get("glm-ocr-llamacpp")
    assert b.backend == :openai and b.mode == a.mode
    assert b.prompt == a.prompt and b.prompts == a.prompts
    assert Enum.map(Models.pipeline("glm-llamacpp"), & &1.name) == ["glm-ocr-llamacpp"]
  end
end
