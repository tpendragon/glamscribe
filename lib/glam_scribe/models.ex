defmodule GlamScribe.Models do
  @moduledoc """
  Registry of recognizer models and of *pipelines* (ordered escalation tiers).

  A pipeline is a list of model names; the first is tried on every region,
  and a region is re-run on the next tier only when `GlamScribe.Quality`
  flags the output. `mode: :page` models get the whole page (they do their
  own layout); `mode: :region` models get one cropped layout region.
  """

  @generic_prompt """
  Transcribe all of the text in this image exactly as written, in natural reading order. \
  Preserve the original spelling, punctuation and line breaks, and the original character \
  forms (keep traditional characters traditional; do not modernize or simplify). Do not \
  translate, summarize, correct or describe anything, and skip seal impressions and \
  stamps. Output only the transcription.\
  """

  @genizah_prompt File.read!(
                    Path.expand(
                      "../../priv/prompts/genizah_qwen_fragment_transcribe.txt",
                      __DIR__
                    )
                  )
  @external_resource Path.expand(
                       "../../priv/prompts/genizah_qwen_fragment_transcribe.txt",
                       __DIR__
                     )

  @frontier_prompt """
  Transcribe all of the text on this page image exactly as written, in natural human reading \
  order (columns, then captions; marginal notes, rotated or vertical annotations and signatures \
  where a reader would meet them). Be diplomatic: keep original spelling, punctuation, \
  capitalization, abbreviations and character forms; do not correct, modernize, translate, \
  restore or complete anything from memory. Omit struck-through text; include insertions in \
  place. Mark illegible characters or words with [?]. Separate blocks with a blank line. Skip \
  seals, stamps' decorative text and library marks. Output only the transcription.\
  """

  # Strict diplomatic rules, written from the GT-vs-Gemini adjudication
  # (2026-11-25): frontier models normalize, modernize, add diacritics,
  # correct misprints, and fill formulas from memory.
  @precise_prompt """
  You are producing a strict diplomatic transcription of this page image for a scholarly \
  ground-truth dataset. Transcribe exactly what is written, character by character.

  Rules:
  1. Reading order: natural human order — headings, then columns (left→right for left-to-right \
  scripts, right→left for Arabic/Hebrew; vertical CJK columns right→left), then captions; \
  marginal notes, rotated or vertical annotations and signatures as separate blocks where a \
  reader meets them. Separate blocks with one blank line; within a paragraph join wrapped lines \
  and rejoin words hyphenated at line ends. For manuscripts and verse, keep one written line per line.
  2. Character forms: keep exactly the forms on the page. Do NOT convert traditional Chinese to \
  simplified or vice versa; do NOT modernize spelling, orthography or typewriter conventions \
  (e.g. keep Urdu ن where the typist wrote it, keep long s ſ, keep archaic spellings).
  3. Do NOT add anything absent from the page: no vowel points, harakat, hamza, accents or \
  punctuation that are not written; do not correct misprints or misspellings — reproduce them.
  4. Never complete, restore or substitute text from memory — not formulas, quotations, \
  scripture, poems, names or standard phrases. Transcribe only what is visible.
  5. If letters are cut off, faded or illegible, write what is visible and mark the uncertain \
  part with [?]. Do not guess.
  6. Omit struck-through text; include insertions at their place. Keep abbreviations as written.
  7. Skip lettering that is part of a picture, photograph or illustration, seals, stamps, and \
  library/catalog marks. Include printed page numbers and running heads where they appear.
  8. If the page has no text, output nothing.
  Output only the transcription, with no commentary or markup.\
  """

  defp generic_vlm(name, model, params_b, extra \\ %{}) do
    Map.merge(base_vlm(name, model, params_b), extra)
  end

  defp genizah(name, dir) do
    %{
      name: name,
      backend: :openai,
      url: System.get_env("GENIZAH_URL", "http://localhost:8085"),
      model: Path.expand("../../native/vlm_server/models/#{dir}", __DIR__),
      mode: :region,
      params_b: 8,
      prompt: @genizah_prompt,
      max_tokens: 3072,
      logprobs: false,
      # mlx-vlm swaps models per request; don't send parallel requests
      concurrency: 1,
      timeout: 900_000,
      extra_body: %{repetition_penalty: 1.05}
    }
  end

  defp base_vlm(name, model, params_b) do
    %{
      name: name,
      backend: :ollama,
      model: model,
      mode: :region,
      params_b: params_b,
      prompt: @generic_prompt,
      prompts: %{table: @generic_prompt <> " Format tables as Markdown tables."},
      max_tokens: 3072,
      options: %{repeat_penalty: 1.05},
      # share of tokens with p < 0.5 above which a region escalates;
      # calibrated on the eval set (good pages <= 0.035, bad >= 0.13)
      confidence_threshold: 0.08,
      think: false
    }
  end

  @ovis_prompt File.read!(Path.expand("../../priv/prompts/ovisocr3_plain_ocr.txt", __DIR__))
  @external_resource Path.expand("../../priv/prompts/ovisocr3_plain_ocr.txt", __DIR__)
  @dots_layout_prompt File.read!(
                        Path.expand(
                          "../../priv/prompts/dots_mocr_layout_all_en.txt",
                          __DIR__
                        )
                      )
  @external_resource Path.expand("../../priv/prompts/dots_mocr_layout_all_en.txt", __DIR__)

  # dots.mocr's structured prompt: JSON layout elements in reading order,
  # tables as HTML (GlamScribe.DotsLayout); whole page at up to `crop_max` px
  defp dots_layout(name, preset, crop_max) do
    %{
      name: name,
      backend: :openai,
      url: llama_url(),
      model: preset,
      mode: :page,
      params_b: 3,
      prompt: @dots_layout_prompt,
      postprocess: :dots_layout,
      max_tokens: 12_000,
      crop_max: crop_max,
      logprobs: false,
      extra_body: %{temperature: 0.1, top_p: 0.9}
    }
  end

  # DRY (llama.cpp's repetition sampler) for Chandra: greedy decoding loops
  # on some pages (an Arabic verb paradigm, a genealogy's "ibn Muhammad")
  # until the token limit. Only repeats of 8+ tokens are penalized, so words a
  # page repeats aren't (a 2-token threshold garbled repeated Hebrew words in
  # the browser build). Ar. manuscripts 0.229 -> 0.169 cer_w natively, Hebrew
  # print unchanged; the browser build uses the same (browser_worker/ocr.js).
  # llama-server only: mlx-vlm has no DRY.
  @chandra_dry %{multiplier: 0.8, allowed_length: 8}

  @doc "Chandra's DRY settings (the browser build's must match)."
  def chandra_dry, do: @chandra_dry

  @chandra_prompt File.read!(Path.expand("../../priv/prompts/chandra_ocr.txt", __DIR__))
  @external_resource Path.expand("../../priv/prompts/chandra_ocr.txt", __DIR__)

  # GGUF variants served by one llama.cpp `llama-server` (native/llama/serve,
  # native/llama/models.ini): {spec to copy, llama preset id, new name}. Same
  # prompts/postprocessing as the original; only the runtime differs.
  @gguf [
    {"glm-ocr", "glm-ocr", "glm-ocr-gguf"},
    {"chandra2", "chandra2-q8", "chandra2-gguf-q8"},
    {"chandra2-page", "chandra2-q8", "chandra2-page-gguf-q8"},
    {"chandra2-page", "chandra2-q4", "chandra2-page-gguf-q4"},
    {"lightonocr3-4b", "lightonocr3-4b-q8", "lightonocr3-4b-gguf-q8"},
    {"lightonocr3-4b", "lightonocr3-4b-q4", "lightonocr3-4b-gguf-q4"},
    {"ovisocr3", "ovisocr3-f16", "ovisocr3-gguf"},
    {"qwen35-4b", "qwen35-4b-q8", "qwen35-4b-gguf"}
  ]

  # Routed pipelines -> their llama.cpp equivalents (OCR_RUNTIME=gguf).
  # Pipelines without a GGUF equivalent (Nemotron, Tesseract, Genizah) stay.
  @gguf_pipelines %{
    "chandra-page" => "chandra-page-gguf-q8",
    "lighton4b" => "lighton4b-gguf-q8",
    "ovis" => "ovis-gguf",
    "qwen35-4b>chandra" => "qwen35-4b-gguf>chandra-gguf",
    "glm" => "glm-gguf"
  }

  @doc "Which runtime routed pipelines use: :native (MLX/Ollama) or :gguf (llama-server)."
  def runtime, do: Application.get_env(:glam_scribe, :ocr_runtime, :native)

  @doc "The pipeline to actually run for `name` under the configured runtime."
  def for_runtime(name, runtime \\ runtime())
  def for_runtime(name, :gguf), do: Map.get(@gguf_pipelines, name, name)
  def for_runtime(name, _), do: name

  @doc """
  The routed pipelines this machine can run, by canonical name (what a
  volunteer worker tells the coordinator it hosts). Under `:gguf`, the
  pipelines whose GGUF weights are all downloaded (`mix ocr.fetch_models`);
  under `:native`, every pipeline (a lab machine with all services).
  """
  def hostable_pipelines(runtime \\ runtime())

  def hostable_pipelines(:gguf) do
    manifest = GlamScribe.Weights.manifest()

    @gguf_pipelines
    |> Enum.filter(fn {_canonical, gguf} ->
      gguf
      |> pipeline()
      |> Enum.all?(fn spec ->
        files = GlamScribe.Weights.select(manifest, [spec.model])

        files != [] and
          Enum.all?(files, fn {f, _} -> File.exists?(Path.join(GlamScribe.Weights.dir(), f)) end)
      end)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  def hostable_pipelines(_), do: pipelines() |> Map.keys() |> Enum.sort()

  @doc "llama.cpp server URL for GGUF models."
  def llama_url, do: System.get_env("LLAMA_URL", "http://localhost:8090")

  defp base_models do
    m = native_models()

    gguf =
      Map.new(@gguf, fn {from, preset, name} ->
        spec =
          m
          |> Map.fetch!(from)
          |> Map.merge(%{name: name, backend: :openai, url: llama_url(), model: preset})
          # llama-server returns OpenAI-style token logprobs; keep them where
          # escalation depends on confidence
          |> Map.put(:logprobs, is_number(m[from][:confidence_threshold]))
          |> Map.update(:extra_body, nil, &llama_sampling/1)
          |> llama_dry()
          |> Map.put(:gguf_of, from)

        {name, spec}
      end)

    Map.merge(m, gguf)
  end

  # a spec's `dry` as llama-server's DRY parameters
  defp llama_dry(%{dry: %{multiplier: m, allowed_length: a}} = spec),
    do:
      Map.put(
        spec,
        :extra_body,
        Map.merge(spec[:extra_body] || %{}, %{dry_multiplier: m, dry_allowed_length: a})
      )

  defp llama_dry(spec), do: spec

  # llama-server's name for the repetition penalty
  defp llama_sampling(body) do
    {v, b} = Map.pop(body, :repetition_penalty)
    if v, do: Map.put(b, :repeat_penalty, v), else: b
  end

  defp native_models do
    %{
      "kotenocr" => %{
        name: "kotenocr",
        backend: :openai,
        url: System.get_env("KOTENOCR_URL", "http://localhost:8770"),
        model: "ndlkotenocr-lite",
        mode: :page,
        params_b: 0.05,
        prompt: "OCR",
        max_tokens: 4096,
        logprobs: false
      },
      # Classic det+rec line OCR on CPU (PP-OCRv6 / v5 script recognizers on
      # ONNX Runtime). Page mode: it has its own text detector.
      "rapidocr" => %{
        name: "rapidocr",
        backend: :openai,
        url: System.get_env("CLASSIC_URL", "http://localhost:8771"),
        model: "rapidocr:en",
        model_for: %{
          latin: "rapidocr:es",
          cyrillic: "rapidocr:ru",
          arabic: "rapidocr:ar",
          japanese: "rapidocr:japan",
          han: "rapidocr:chinese_cht",
          greek: "rapidocr:el",
          default: "rapidocr:en"
        },
        mode: :page,
        params_b: 0.02,
        prompt: "OCR",
        max_tokens: 4096,
        logprobs: false
      },
      "lightonocr3-4b" => %{
        name: "lightonocr3-4b",
        backend: :openai,
        url: System.get_env("LIGHTON_URL", "http://localhost:8082"),
        model: Path.expand("../../native/vlm_server/models/LightOnOCR-3-4B-mlx-8bit", __DIR__),
        mode: :region,
        params_b: 4,
        # transcription mode: image only, no text prompt
        prompt: "",
        postprocess: :lighton,
        max_tokens: 4096,
        logprobs: false
      },
      # LightOnOCR-3 small sizes, whole page (how a browser would run them).
      # 0.8B: Qwen3.5 architecture; 1B: the LightOnOCR-2-1B architecture,
      # so it can reuse the existing transformers.js export path.
      "lightonocr3-0.8b-page" => %{
        name: "lightonocr3-0.8b-page",
        backend: :openai,
        url: System.get_env("LIGHTON3_08B_URL", "http://localhost:8086"),
        model: "lightonai/LightOnOCR-3-0.8B",
        mode: :page,
        params_b: 0.8,
        prompt: "",
        postprocess: :lighton,
        max_tokens: 8192,
        crop_max: 1540,
        concurrency: 1,
        logprobs: false
      },
      "lightonocr3-1b-page" => %{
        name: "lightonocr3-1b-page",
        backend: :openai,
        url: System.get_env("LIGHTON3_1B_URL", "http://localhost:8087"),
        model: "lightonai/LightOnOCR-3-1B",
        mode: :page,
        params_b: 1,
        prompt: "",
        postprocess: :lighton,
        max_tokens: 8192,
        crop_max: 1540,
        concurrency: 1,
        logprobs: false
      },
      "nemotron-parse" => %{
        name: "nemotron-parse",
        backend: :openai,
        url: System.get_env("NEMOTRON_URL", "http://localhost:8083"),
        model: "geoHeil/Nemotron-3.5-Parse-MLX-bf16",
        mode: :region,
        params_b: 0.63,
        prompt: "</s><s><predict_bbox><predict_classes><output_markdown><predict_text_in_pic>",
        postprocess: :nemotron,
        concurrency: 1,
        max_tokens: 4096,
        logprobs: false
      },
      "mineru" => %{
        name: "mineru",
        backend: :openai,
        url: System.get_env("MINERU_URL", "http://localhost:8772"),
        model: "mineru-vlm",
        mode: :page,
        params_b: 1.2,
        prompt: "OCR",
        max_tokens: 8192,
        logprobs: false,
        timeout: 900_000
      },
      # Kraken (BLLA line segmentation + script-specific HTR models). Page mode.
      # CATMuS output is graphemic (abbreviations kept) — compare with cer_dipl.
      "kraken" => %{
        name: "kraken",
        backend: :openai,
        url: System.get_env("HTR_URL", "http://localhost:8774"),
        model: "kraken:catmus-medieval",
        model_for: %{
          latin: "kraken:catmus-medieval",
          greek: "kraken:greek",
          hebrew: "kraken:hebrew",
          default: "kraken:catmus-medieval"
        },
        mode: :page,
        params_b: 0.01,
        prompt: "OCR",
        max_tokens: 8192,
        logprobs: false,
        timeout: 900_000
      },
      # Cairo Genizah AI fine-tunes of Qwen3-VL-8B (LoRA on LM + vision tower,
      # merged + 8-bit MLX). v21b: religious/literary; v22a: documentary + print.
      "genizah-v21b" => genizah("genizah-v21b", "qwen3-vl-8b-hebrew-v21b-step1200-mlx-8bit"),
      "genizah-v22a" => genizah("genizah-v22a", "qwen3-vl-8b-hebrew-v22a-step1300-mlx-8bit"),
      # Tesseract 5 (classic LSTM line OCR, CPU) via classic_server. Page mode.
      "tesseract" => %{
        name: "tesseract",
        backend: :openai,
        url: System.get_env("CLASSIC_URL", "http://localhost:8771"),
        model: "tesseract:eng",
        model_for: %{
          latin: "tesseract:eng+spa+lat",
          cyrillic: "tesseract:rus+ukr",
          arabic: "tesseract:ara+urd+fas",
          japanese: "tesseract:jpn_vert+jpn",
          han: "tesseract:chi_tra_vert+chi_sim",
          greek: "tesseract:ell+grc",
          hebrew: "tesseract:heb",
          default: "tesseract:eng"
        },
        mode: :page,
        params_b: 0.01,
        prompt: "OCR",
        max_tokens: 8192,
        logprobs: false
      },
      # Frontier reference reader (Vertex AI, billed; spend-guarded in GlamScribe.Gemini)
      "gemini-argon" => %{
        name: "gemini-argon",
        backend: :gemini,
        model: "gemini-4-argon",
        mode: :page,
        params_b: nil,
        prompt: @frontier_prompt,
        max_tokens: 16_384,
        logprobs: false,
        timeout: 900_000
      },
      "gemini-argon-hires" => %{
        name: "gemini-argon-hires",
        backend: :gemini,
        model: "gemini-4-argon",
        mode: :page,
        params_b: nil,
        prompt: @precise_prompt,
        media_resolution: :ultra_high,
        crop_max: 3000,
        max_tokens: 16_384,
        logprobs: false,
        timeout: 900_000
      },
      "gemini-neon-hires" => %{
        name: "gemini-neon-hires",
        backend: :gemini,
        model: "gemini-4-neon",
        mode: :page,
        params_b: nil,
        prompt: @precise_prompt,
        media_resolution: :ultra_high,
        crop_max: 3000,
        max_tokens: 32_768,
        prices: %{input: 3.0, output: 15.0},
        thinking_level: "MEDIUM",
        logprobs: false,
        timeout: 900_000
      },
      # Nemotron reading the whole page with its own layout (best on print)
      "nemotron-page" => %{
        name: "nemotron-page",
        backend: :openai,
        url: System.get_env("NEMOTRON_URL", "http://localhost:8083"),
        model: "geoHeil/Nemotron-3.5-Parse-MLX-bf16",
        mode: :page,
        params_b: 0.63,
        prompt: "</s><s><predict_bbox><predict_classes><output_markdown><predict_text_in_pic>",
        postprocess: :nemotron,
        concurrency: 1,
        crop_max: 2000,
        max_tokens: 8192,
        logprobs: false
      },
      "ovisocr3" => %{
        name: "ovisocr3",
        backend: :openai,
        url: System.get_env("OVIS_URL", "http://localhost:8084"),
        model: Path.expand("../../native/vlm_server/models/OvisOCR3-mlx-bf16", __DIR__),
        mode: :region,
        params_b: 0.8,
        prompt: @ovis_prompt,
        max_tokens: 2048,
        logprobs: false,
        extra_body: %{repetition_penalty: 1.05}
      },
      "paddleocr-vl" => %{
        name: "paddleocr-vl",
        backend: :openai,
        url: System.get_env("PADDLEVL_URL", "http://localhost:8081"),
        model: "OpenGryd/PaddleOCR-VL-1.6-MLX-16bit",
        mode: :region,
        params_b: 0.9,
        prompt: "OCR:",
        prompts: %{table: "Table Recognition:", formula: "Formula Recognition:"},
        max_tokens: 2048,
        logprobs: false
      },
      "chandra2" => %{
        name: "chandra2",
        backend: :openai,
        url: System.get_env("CHANDRA_URL", "http://localhost:8080"),
        model: "jefflaporte/chandra-ocr-2-MLX-8bit",
        mode: :region,
        params_b: 5,
        prompt: @chandra_prompt,
        postprocess: :html,
        max_tokens: 4096,
        logprobs: false,
        dry: @chandra_dry
      },
      # dots.mocr (rednote-hilab, 3B), whole page through llama-server
      # (prithivMLmods/dots.mocr-GGUF). Its plain-OCR prompt; tables come
      # back as HTML.
      "dots-mocr-page-gguf-q8" => %{
        name: "dots-mocr-page-gguf-q8",
        backend: :openai,
        url: llama_url(),
        model: "dots-mocr-q8",
        mode: :page,
        params_b: 3,
        prompt: "Extract the text content from this image.",
        postprocess: :html,
        max_tokens: 8192,
        crop_max: 2000,
        logprobs: false,
        extra_body: %{temperature: 0.1, top_p: 0.9}
      },
      # the same model with its structured prompt: JSON layout elements in
      # reading order, tables as HTML (GlamScribe.DotsLayout)
      "dots-mocr-layout-page-gguf-q8" =>
        dots_layout("dots-mocr-layout-page-gguf-q8", "dots-mocr-q8", 2000),
      # how a browser build would have to read pages (~1 MP; 4-bit weights)
      "dots-mocr-layout-1mp-gguf-q8" =>
        dots_layout("dots-mocr-layout-1mp-gguf-q8", "dots-mocr-q8", 1200),
      "dots-mocr-layout-1mp-gguf-q4" =>
        dots_layout("dots-mocr-layout-1mp-gguf-q4", "dots-mocr-q4", 1200),
      "chandra2-page" => %{
        name: "chandra2-page",
        backend: :openai,
        url: System.get_env("CHANDRA_URL", "http://localhost:8080"),
        model: "jefflaporte/chandra-ocr-2-MLX-8bit",
        mode: :page,
        params_b: 5,
        prompt: @chandra_prompt,
        postprocess: :html,
        max_tokens: 8192,
        crop_max: 2000,
        logprobs: false,
        dry: @chandra_dry
      },
      "glm-ocr" => %{
        name: "glm-ocr",
        backend: :ollama,
        model: "glm-ocr:latest",
        mode: :region,
        params_b: 0.9,
        prompt: "Text Recognition:",
        prompts: %{table: "Table Recognition:", formula: "Formula Recognition:"},
        max_tokens: 2048
      },
      "qwen35-0.8b" => generic_vlm("qwen35-0.8b", "qwen3.5:0.8b", 0.8),
      "qwen35-2b" => generic_vlm("qwen35-2b", "qwen3.5:2b", 2),
      "qwen35-4b" => generic_vlm("qwen35-4b", "qwen3.5:4b", 4),
      "qwen35-9b" => generic_vlm("qwen35-9b", "qwen3.5:9b", 9),
      "qwen38-27b" => generic_vlm("qwen38-27b", "qwen3.8:27b", 27),
      "gemma3-27b" => generic_vlm("gemma3-27b", "gemma3:27b", 27, %{confidence_threshold: nil}),
      "gemma4-e2b" => generic_vlm("gemma4-e2b", "gemma4:e2b", 2.3, %{confidence_threshold: nil}),
      "gemma4-e4b" => generic_vlm("gemma4-e4b", "gemma4:e4b", 4.5, %{confidence_threshold: nil})
    }
  end

  @pipelines %{
    # layout/segmentation only, no OCR
    "none" => [],
    "glm" => ["glm-ocr"],
    "glm-gguf" => ["glm-ocr-gguf"],
    "chandra-page-gguf-q8" => ["chandra2-page-gguf-q8"],
    "chandra-page-gguf-q4" => ["chandra2-page-gguf-q4"],
    "lighton4b-gguf-q8" => ["lightonocr3-4b-gguf-q8"],
    "lighton4b-gguf-q4" => ["lightonocr3-4b-gguf-q4"],
    "ovis-gguf" => ["ovisocr3-gguf"],
    "qwen35-4b-gguf" => ["qwen35-4b-gguf"],
    "qwen35-4b-gguf>chandra-gguf" => ["qwen35-4b-gguf", "chandra2-gguf-q8"],
    "dots-mocr-gguf-q8" => ["dots-mocr-page-gguf-q8"],
    "dots-mocr-layout-gguf-q8" => ["dots-mocr-layout-page-gguf-q8"],
    "dots-mocr-layout-1mp-gguf-q8" => ["dots-mocr-layout-1mp-gguf-q8"],
    "dots-mocr-layout-1mp-gguf-q4" => ["dots-mocr-layout-1mp-gguf-q4"],
    "qwen35-0.8b" => ["qwen35-0.8b"],
    "qwen35-2b" => ["qwen35-2b"],
    "qwen35-4b" => ["qwen35-4b"],
    "qwen35-4b>chandra" => ["qwen35-4b", "chandra2"],
    "qwen35-2b>4b>chandra" => ["qwen35-2b", "qwen35-4b", "chandra2"],
    "qwen35-9b" => ["qwen35-9b"],
    "qwen38" => ["qwen38-27b"],
    "gemma27" => ["gemma3-27b"],
    "gemma4-e2b" => ["gemma4-e2b"],
    "gemma4-e4b" => ["gemma4-e4b"],
    "glm>qwen38" => ["glm-ocr", "qwen38-27b"],
    "chandra" => ["chandra2"],
    "chandra-page" => ["chandra2-page"],
    "paddlevl" => ["paddleocr-vl"],
    "ovis" => ["ovisocr3"],
    "lighton4b" => ["lightonocr3-4b"],
    "lighton3-08b-page" => ["lightonocr3-0.8b-page"],
    "lighton3-1b-page" => ["lightonocr3-1b-page"],
    "nemotron" => ["nemotron-parse"],
    "nemotron-page" => ["nemotron-page"],
    "mineru" => ["mineru"],
    "kraken" => ["kraken"],
    "genizah-v21b" => ["genizah-v21b"],
    "genizah-v22a" => ["genizah-v22a"],
    "ovis>lighton4b" => ["ovisocr3", "lightonocr3-4b"],
    "rapidocr" => ["rapidocr"],
    "tesseract" => ["tesseract"],
    "gemini-argon" => ["gemini-argon"],
    "gemini-argon-hires" => ["gemini-argon-hires"],
    "gemini-neon-hires" => ["gemini-neon-hires"],
    "rapidocr>qwen35-4b>chandra" => ["rapidocr", "qwen35-4b", "chandra2"],
    "ovis>chandra" => ["ovisocr3", "chandra2"],
    "kotenocr" => ["kotenocr"],
    "kotenocr>qwen35-4b" => ["kotenocr", "qwen35-4b"],
    "glm>chandra" => ["glm-ocr", "chandra2"],
    "glm>qwen35-4b>chandra" => ["glm-ocr", "qwen35-4b", "chandra2"]
  }

  def get(name) do
    Map.get(runtime_models(), name) || raise ArgumentError, "unknown model #{name}"
  end

  def all, do: runtime_models()

  def pipeline(name) do
    tiers =
      Map.get(Map.merge(@pipelines, Application.get_env(:glam_scribe, :pipelines, %{})), name) ||
        raise ArgumentError, "unknown pipeline #{name}"

    Enum.map(tiers, &get/1)
  end

  def pipelines, do: Map.merge(@pipelines, Application.get_env(:glam_scribe, :pipelines, %{}))

  @doc """
  Pipelines that only run in a volunteer's browser (on WebGPU:
  transformers.js, `browser_worker/ocr.js`; Nemotron Parse on
  onnxruntime-web, `browser_worker/nemotron.js`; Kraken with PP-OCRv6 on
  onnxruntime-web plus Pyodide, `browser_worker/kraken.js`). The page router may pick them; only
  browsers host them, so the coordinator serves those pages to browsers.
  """
  def browser_pipelines,
    do:
      ~w(browser-lighton3-1b browser-lighton3-4b browser-chandra2 browser-nemotron browser-kraken-ppocr)

  def prompt(spec, task), do: get_in(spec, [:prompts, task]) || spec.prompt

  # Allow config/runtime overrides (e.g. pointing a model at a cloud vLLM URL).
  defp runtime_models do
    overrides = Application.get_env(:glam_scribe, :models, %{})

    Map.merge(base_models(), overrides, fn _k, base, over -> Map.merge(base, over) end)
  end
end
