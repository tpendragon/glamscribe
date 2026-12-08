defmodule GlamScribe.PipelineInfo do
  @moduledoc """
  What each routable pipeline is, for people: the model's full name, who made
  it, where it comes from, its size, and how we run it. Shown on `/models`
  and behind every pipeline label in the interface (`GlamScribeWeb.UI.pipeline/1`).

  Exact runtime model ids come from `GlamScribe.Models` where they exist, so
  the page shows what is actually configured.
  """

  @info %{
    "chandra-page" => %{
      short: "Chandra 2",
      name: "Chandra OCR 2",
      maker: "Datalab",
      source: "datalab-to/chandra-ocr-2",
      size: "≈5B parameters (Qwen3.5-4B architecture)",
      reads: "the whole page at once, returning text, tables (HTML) and layout",
      runs: :cli,
      runtimes: ["chandra-page", "chandra-page-gguf-q8"],
      note: "The accurate pick for most kinds of page in our evals."
    },
    "lighton4b" => %{
      short: "LightOn 3 4B",
      name: "LightOnOCR-3 4B",
      maker: "LightOn",
      source: "lightonai/LightOnOCR-3-4B",
      size: "4B parameters",
      reads: "each layout region separately (PP-DocLayoutV3 regions)",
      runs: :cli,
      runtimes: ["lighton4b", "lighton4b-gguf-q8"],
      note: "Strongest on typescript in our evals."
    },
    "ovis" => %{
      short: "OvisOCR3",
      name: "OvisOCR3",
      maker: "ATH-MaaS",
      source: "ATH-MaaS/OvisOCR3",
      size: "0.8B parameters (a Qwen3.5-0.8B fine-tune)",
      reads: "each layout region separately",
      runs: :cli,
      runtimes: ["ovis", "ovis-gguf"],
      note: "A Chinese/Japanese OCR model."
    },
    "genizah-v21b" => %{
      short: "Genizah",
      name: "Qwen3-VL 8B Hebrew manuscript fine-tune (v21b)",
      maker: "Cairo Genizah AI project (fine-tune of Qwen/Qwen3-VL-8B-Instruct)",
      source: "isaacmg/qwen3-vl-8b-hebrew-v21b-ckpt",
      size: "8B parameters",
      reads: "each layout region separately",
      runs: :cli,
      runtimes: ["genizah-v21b"],
      note: "Trained on Cairo Genizah fragments; used for Hebrew manuscripts."
    },
    "tesseract" => %{
      short: "Tesseract",
      name: "Tesseract 5.5",
      maker: "open source (originally HP, then Google)",
      source: "github.com/tesseract-ocr/tesseract",
      size: "classic LSTM engine, CPU only",
      reads: "the whole page, with language packs chosen from the page's script",
      runs: :cli,
      runtimes: ["tesseract"],
      note: ""
    },
    "nemotron-page" => %{
      short: "Nemotron Parse",
      name: "NVIDIA Nemotron 3.5 Parse",
      maker: "NVIDIA",
      source: "nvidia/Nemotron-3.5-Parse",
      size: "0.63B parameters",
      reads: "the whole page, returning text with layout classes and boxes",
      runs: :cli,
      runtimes: ["nemotron"],
      note: "Fast; strong on clean print."
    },
    "qwen35-4b>chandra" => %{
      short: "Qwen 4B → Chandra",
      name: "Qwen3.5 4B, then Chandra OCR 2 for doubtful regions",
      maker: "Alibaba Qwen; Datalab",
      source: "Qwen/Qwen3.5-4B + datalab-to/chandra-ocr-2",
      size: "4B, then ≈5B parameters",
      reads:
        "each layout region with Qwen3.5 4B; regions the quality checks flag are re-read by Chandra 2",
      runs: :cli,
      runtimes: ["qwen35-4b>chandra", "qwen35-4b-gguf>chandra-gguf"],
      note: "A two-tier pipeline (GlamScribe.Models escalation tiers)."
    },
    "browser-lighton3-1b" => %{
      short: "LightOn 3 1B · browser",
      name: "LightOnOCR-3 1B in the browser",
      maker: "LightOn (our ONNX build)",
      source: "lightonai/LightOnOCR-3-1B → tpendragon/LightOnOCR-3-1B-ONNX (q4)",
      size: "1B parameters, ~730 MB download, ~4 GB memory",
      reads:
        "the whole page (or region by region) at the size the route says, in a volunteer's browser on WebGPU",
      runs: :browser,
      runtimes: [],
      note: "Every browser volunteer can run it."
    },
    "browser-lighton3-4b" => %{
      short: "LightOn 3 4B · browser",
      name: "LightOnOCR-3 4B in the browser",
      maker: "LightOn (our ONNX build)",
      source: "lightonai/LightOnOCR-3-4B → tpendragon/LightOnOCR-3-4B-ONNX (q4)",
      size: "4B parameters, 3.3 GB download, ~12 GB memory",
      reads: "the whole page at 1024 px in a volunteer's browser on WebGPU",
      runs: :browser,
      runtimes: [],
      note: "Opt-in, for machines with 32 GB+ of memory."
    },
    "browser-chandra2" => %{
      short: "Chandra 2 · browser",
      name: "Chandra OCR 2 in the browser",
      maker: "Datalab (our ONNX build)",
      source: "datalab-to/chandra-ocr-2 → tpendragon/chandra-ocr-2-ONNX (q4)",
      size: "≈5B parameters, 3.3 GB download, ~12 GB memory",
      reads: "the whole page, area capped at 2.6 MP, in a volunteer's browser on WebGPU",
      runs: :browser,
      runtimes: [],
      note: "Opt-in, for machines with 32 GB+ of memory."
    },
    "browser-nemotron" => %{
      short: "Nemotron Parse · browser",
      name: "NVIDIA Nemotron 3.5 Parse in the browser",
      maker: "NVIDIA (our ONNX build)",
      source: "nvidia/Nemotron-3.5-Parse → tpendragon/Nemotron-3.5-Parse-ONNX (q4)",
      size: "0.63B parameters, ~470 MB download, ~3 GB memory",
      reads:
        "the whole page at up to 2048×1664, in a volunteer's browser on WebGPU (onnxruntime-web)",
      runs: :browser,
      runtimes: [],
      note: "Light enough for every browser volunteer."
    },
    "browser-kraken-ppocr" => %{
      short: "Kraken PP-OCRv6 · browser",
      name: "Kraken with PP-OCRv6 medium in the browser",
      maker:
        "Kraken (Benjamin Kiessling et al.); PP-OCRv6 model by small-models-for-glam (our ONNX build)",
      source: "kraken 7.2 blla segmentation + small-models-for-glam/kraken-ppocrv6-medium",
      size: "two small networks (~70 MB) plus Pyodide (~40 MB), ~110 MB download, ~3 GB memory",
      reads:
        "line by line: finds baselines, then reads each line letter for letter (abbreviations unexpanded), in a volunteer's browser (onnxruntime-web, Pyodide)",
      runs: :browser,
      runtimes: [],
      note: "Manuscripts in Latin, Hebrew, Arabic and Greek scripts; runs without a GPU."
    },
    # retired browser pipelines, still named by older readings (not listed in ids/0)
    "browser-glm" => %{
      short: "GLM-OCR · browser",
      name: "GLM-OCR in the browser",
      maker: "Zhipu AI (our ONNX build)",
      source: "",
      size: "",
      reads: "the whole page, in a volunteer's browser (no longer used)",
      runs: :browser,
      runtimes: [],
      note: "No longer used."
    },
    "browser-lighton1b" => %{
      short: "LightOn 1B · browser",
      name: "LightOnOCR 1B in the browser",
      maker: "LightOn (our ONNX build)",
      source: "",
      size: "",
      reads: "the whole page, in a volunteer's browser (no longer used)",
      runs: :browser,
      runtimes: [],
      note: "No longer used."
    },
    "none" => %{
      short: "No OCR",
      name: "Nothing to read",
      maker: "",
      source: "",
      size: "",
      reads: "pages with no text (blank, image only) are marked done without OCR",
      runs: :none,
      runtimes: [],
      note: ""
    }
  }

  @doc "The routable pipelines described, in display order."
  def ids,
    do: ~w(chandra-page lighton4b ovis nemotron-page qwen35-4b>chandra genizah-v21b tesseract
           browser-lighton3-1b browser-lighton3-4b browser-chandra2 browser-nemotron
           browser-kraken-ppocr none)

  @doc "Info for a pipeline (unknown ones get a plain entry named after themselves)."
  def get(id) do
    case @info[id] do
      nil ->
        %{
          short: id,
          name: id,
          maker: "",
          source: "",
          size: "",
          reads: "",
          runs: :cli,
          runtimes: [],
          note: ""
        }

      info ->
        Map.put(info, :configured, configured(info.runtimes))
    end
  end

  @doc "Short label for tables and chips."
  def short(id), do: get(id).short

  @doc "One line for tooltips: name, maker, size, how it reads."
  def tooltip(id) do
    i = get(id)
    [i.name, i.maker, i.size, i.reads] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
  end

  @doc "A DOM-safe anchor for `/models#…`."
  def anchor(id), do: "model-" <> String.replace(id, ~r/[^a-z0-9-]/, "-")

  # the configured model ids behind a pipeline's runtimes, e.g. MLX and GGUF builds
  defp configured(runtimes) do
    for r <- runtimes, specs = safe_pipeline(r), specs != [] do
      %{runtime: r, models: Enum.map(specs, &Path.basename(to_string(&1.model)))}
    end
  end

  defp safe_pipeline(r) do
    GlamScribe.Models.pipeline(r)
  rescue
    _ -> []
  end
end
