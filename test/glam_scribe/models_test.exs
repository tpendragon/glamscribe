defmodule GlamScribe.ModelsTest do
  # mutates :glam_scribe application env
  use ExUnit.Case, async: false

  alias GlamScribe.Models

  import GlamScribe.TestEnv, only: [put_env: 2]

  test "every pipeline references existing models" do
    for {name, tiers} <- Models.pipelines() do
      # "none" (layout only) is handled by PageProcessor
      if name != "none",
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
      assert spec[:postprocess] in [nil, :html, :nemotron, :lighton, :dots_layout], key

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
    put_env(:models, %{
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
    put_env(:pipelines, %{
      "custom" => ["glm-ocr", "qwen35-9b"],
      "glm" => ["qwen35-2b"]
    })

    assert Enum.map(Models.pipeline("custom"), & &1.name) == ["glm-ocr", "qwen35-9b"]
    assert Enum.map(Models.pipeline("glm"), & &1.name) == ["qwen35-2b"]
    assert Map.has_key?(Models.pipelines(), "chandra")
  end

  test "a pipeline override referencing an unknown model raises when resolved" do
    put_env(:pipelines, %{"broken" => ["missing"]})
    assert_raise ArgumentError, ~r/unknown model missing/, fn -> Models.pipeline("broken") end
  end

  test "GGUF variants copy their source spec and only change the runtime" do
    for {name, spec} <- Models.all(), from = spec[:gguf_of] do
      src = Models.get(from)
      assert spec.backend == :openai and spec.url == Models.llama_url(), name
      assert spec.prompt == src.prompt and spec.mode == src.mode, name
      assert spec[:postprocess] == src[:postprocess], name
      assert spec[:prompts] == src[:prompts], name
      refute spec.model == src.model, name
    end

    assert Enum.map(Models.pipeline("chandra-page-gguf-q8"), & &1.name) == [
             "chandra2-page-gguf-q8"
           ]
  end

  test "GGUF variants keep logprobs only where confidence drives escalation" do
    assert Models.get("qwen35-4b-gguf").logprobs
    assert Models.get("qwen35-4b-gguf").confidence_threshold == 0.08
    refute Models.get("chandra2-page-gguf-q8").logprobs
  end

  test "repetition penalty is renamed for llama-server" do
    assert Models.get("ovisocr3").extra_body == %{repetition_penalty: 1.05}
    assert Models.get("ovisocr3-gguf").extra_body == %{repeat_penalty: 1.05}
  end

  test "the gguf runtime maps routed pipelines to existing GGUF pipelines" do
    for name <- ~w(chandra-page lighton4b ovis qwen35-4b>chandra glm) do
      gguf = Models.for_runtime(name, :gguf)
      refute gguf == name
      assert Enum.all?(Models.pipeline(gguf), & &1[:gguf_of]), gguf
    end

    # no GGUF/llama.cpp version of the same model: stays as is (MLX/Python)
    assert Models.for_runtime("genizah-v21b", :gguf) == "genizah-v21b"
    assert Models.for_runtime("nemotron-page", :gguf) == "nemotron-page"
    assert Models.for_runtime("chandra-page", :native) == "chandra-page"
  end

  test "hostable_pipelines: GGUF pipelines with downloaded weights, canonical names" do
    dir = Path.join(System.tmp_dir!(), "gguf_host_#{System.unique_integer([:positive])}")
    put_env(:gguf_dir, dir)
    on_exit(fn -> File.rm_rf(dir) end)

    assert Models.hostable_pipelines(:gguf) == []

    File.mkdir_p!(dir)

    for {f, _} <- GlamScribe.Weights.select(GlamScribe.Weights.manifest(), ["ovisocr3-f16"]),
        do: File.write!(Path.join(dir, f), "")

    assert Models.hostable_pipelines(:gguf) == ["ovis"]
    native = Models.hostable_pipelines(:native)
    assert "genizah-v21b" in native and "chandra-page" in native
    # the configured runtime (native in tests) by default
    assert Models.hostable_pipelines() == native
    refute Enum.any?(Models.browser_pipelines(), &(&1 in native))
  end

  test "Chandra runs with DRY on llama-server, and the browser build matches it" do
    %{multiplier: m, allowed_length: a} = Models.chandra_dry()

    for name <- ~w(chandra2-page-gguf-q8 chandra2-page-gguf-q4 chandra2-gguf-q8) do
      assert %{dry_multiplier: ^m, dry_allowed_length: ^a} = Models.get(name).extra_body, name
    end

    # other llama-server models keep their own sampling, without DRY
    refute Map.has_key?(Models.get("lightonocr3-4b-gguf-q8")[:extra_body] || %{}, :dry_multiplier)
    # mlx-vlm has no DRY: the native spec only carries it for llama-server
    refute Map.has_key?(Models.get("chandra2-page")[:extra_body] || %{}, :dry_multiplier)

    ocr = File.read!(Path.expand("../../browser_worker/ocr.js", __DIR__))
    assert ocr =~ "dry: { multiplier: #{m}, allowedLength: #{a} }"
  end

  test "every GGUF preset is declared in native/llama/models.ini" do
    ini = File.read!(Path.expand("../../native/llama/models.ini", __DIR__))

    for {_, spec} <- Models.all(), spec[:gguf_of] do
      assert ini =~ "[#{spec.model}]", "missing preset #{spec.model}"
    end
  end

  test "dots.mocr runs whole pages on llama-server, with its weights pinned" do
    spec = Models.get("dots-mocr-page-gguf-q8")
    assert Models.pipeline("dots-mocr-gguf-q8") == [spec]
    assert %{backend: :openai, mode: :page, postprocess: :html} = spec
    assert spec.url == Models.llama_url()

    ini = File.read!(Path.expand("../../native/llama/models.ini", __DIR__))
    assert ini =~ "[#{spec.model}]"

    files = GlamScribe.Weights.select(GlamScribe.Weights.manifest(), [spec.model])

    assert files |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
             ["dots.mocr.Q8_0.gguf", "dots.mocr.mmproj-f16.gguf"]
  end
end
