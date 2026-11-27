// OCR with a vision-language model in the browser via transformers.js.
// Used by glm.html (benchmark) and worker.js (volunteer worker).
//
//   const ocr = await loadOcr({ model: "onnx-community/GLM-OCR-ONNX", device: "webgpu", dtype: "q4f16" })
//   const { text, ...timings } = await ocr.recognize(imageBlob, { maxSide: 1024 })
import {
  AutoProcessor, AutoModelForImageTextToText, RawImage, TextStreamer, env,
} from "./node_modules/@huggingface/transformers/dist/transformers.js"; // self-contained bundle (includes onnxruntime-web)

export const RUNTIME = "transformers.js@4.3.2";

// Model files: served from ./models/ when present (the spike downloads them
// there), otherwise straight from the Hugging Face CDN.
export function configure({ localOnly = true } = {}) {
  // A path, not a full URL: transformers.js 4.3.2 skips its local-file probe
  // when localModelPath starts with http(s):, and then can't find the tokenizer.
  env.localModelPath = new URL("./models/", import.meta.url).pathname;
  env.allowLocalModels = true;
  env.allowRemoteModels = !localOnly;
  // Serve ORT's .wasm ourselves instead of from jsdelivr (version must match the bundle).
  const ortDir = "./node_modules/@huggingface/transformers/node_modules/onnxruntime-web/dist/";
  env.backends.onnx.wasm.wasmPaths = {
    mjs: new URL(ortDir + "ort-wasm-simd-threaded.asyncify.mjs", import.meta.url).href,
    wasm: new URL(ortDir + "ort-wasm-simd-threaded.asyncify.wasm", import.meta.url).href,
  };
}

// Per-model conventions (prompts match lib/ocr_runner/models.ex).
// `imageFirst`: the processor's argument order — Qwen-style processors (GLM)
// take (text, image), Pixtral-style ones (LightOnOCR) take (image, text).
// `pipeline` is the name results are submitted under; `dtype` is the
// quantization that works on WebGPU (LightOn's q4f16 outputs "!!!!", so q4).
// The coordinator only sends a page to a browser when the router picked that
// browser pipeline for it.
export const MODELS = {
  "onnx-community/GLM-OCR-ONNX": {
    prompt: "Text Recognition:", imageFirst: false,
    pipeline: "browser-glm", dtype: { webgpu: "q4f16", wasm: "q4" },
    label: "GLM-OCR 0.9B (650 MB download, ~3 GB memory)",
  },
  // Our q4 export (model_server/scripts/export_lighton3_onnx.py (preset 1b)): the
  // LightOnOCR-2-1B graphs with LightOnOCR-3-1B's weights swapped in.
  // Our q4 export of LightOnOCR-3-0.8B onto onnx-community's Qwen3.5-0.8B
  // graphs (same script, preset 0.8b). Qwen-style processor: (text, image).
  // Benchmark only (bench_ocr.mjs): onnx-community's own Qwen3.5-0.8B build,
  // to compare speed with our exports of the same architecture.
  "onnx-community/Qwen3.5-0.8B-ONNX": {
    prompt: "Transcribe the text in this image.", imageFirst: false,
    pipeline: "bench-qwen35-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "Qwen3.5 0.8B (benchmark only)",
  },
  "ocr-runner/LightOnOCR-3-0.8B-ONNX": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-3 0.8B (smaller)",
  },
  "ocr-runner/LightOnOCR-3-1B-ONNX": {
    prompt: "", imageFirst: true,
    pipeline: "browser-lighton3-1b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-3 1B (~7 GB memory)",
  },
  "onnx-community/LightOnOCR-2-1B-ONNX": {
    prompt: "", imageFirst: true, // LightOnOCR wants no text prompt
    pipeline: "browser-lighton1b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-2 1B (more accurate; ~7 GB memory)",
  },
};

export async function loadOcr({ model, device = "webgpu", dtype = "q4f16", localOnly = true, progress }) {
  configure({ localOnly });
  const t0 = performance.now();
  const processor = await AutoProcessor.from_pretrained(model);
  const vlm = await AutoModelForImageTextToText.from_pretrained(model, {
    device, dtype, progress_callback: progress,
    // GLM-OCR-ONNX's config.json only declares external-data files for the
    // fp32/fp16 graphs, so without this the q4/q4f16 weights (*.onnx_data)
    // are never fetched ("Module.MountedFiles is not available").
    // Every q4/q4f16 graph has exactly one data file.
    use_external_data_format: 1,
  });
  const load_ms = performance.now() - t0;

  // Downscale so the longest side is `maxSide` px. The vision encoder's cost
  // grows with the square of the patch count, so this is the main speed knob.
  // `rotate` is how far the page is off upright (the router's answer: 0, 90,
  // 180 or 270); we turn it back clockwise by 360 - rotate, like the Elixir
  // pipeline does.
  async function toRawImage(blob, maxSide, rotate = 0) {
    const bmp = await createImageBitmap(blob);
    const s = Math.min(1, maxSide / Math.max(bmp.width, bmp.height));
    const w = Math.round(bmp.width * s), h = Math.round(bmp.height * s);
    const fix = (360 - rotate) % 360;
    const quarter = fix === 90 || fix === 270;
    const cw = quarter ? h : w, ch = quarter ? w : h;
    const canvas = new OffscreenCanvas(cw, ch);
    const ctx = canvas.getContext("2d");
    ctx.imageSmoothingQuality = "high";
    ctx.translate(cw / 2, ch / 2);
    ctx.rotate((fix * Math.PI) / 180);
    ctx.drawImage(bmp, -w / 2, -h / 2, w, h);
    const { data } = ctx.getImageData(0, 0, cw, ch);
    return new RawImage(data, cw, ch, 4).rgb();
  }

  async function recognize(blob, { maxSide = 1024, maxNewTokens = 2048, rotate = 0 } = {}) {
    const t0 = performance.now();
    const image = await toRawImage(blob, maxSide, rotate);
    const { prompt: promptText, imageFirst } = MODELS[model];
    const content = promptText ? [{ type: "image" }, { type: "text", text: promptText }] : [{ type: "image" }];
    const prompt = processor.apply_chat_template([{ role: "user", content }], { add_generation_prompt: true });
    const inputs = imageFirst ? await processor(image, prompt) : await processor(prompt, image);
    const t1 = performance.now();

    // Count generated tokens and time the first one (= vision encoder + prefill).
    let firstTokenAt = null, nTokens = 0;
    const streamer = new TextStreamer(processor.tokenizer, {
      skip_prompt: true,
      callback_function: () => {},
      token_callback_function: () => { nTokens++; firstTokenAt ??= performance.now(); },
    });
    const out = await vlm.generate({ ...inputs, max_new_tokens: maxNewTokens, do_sample: false, streamer });
    const t2 = performance.now();

    const promptLen = inputs.input_ids.dims.at(-1);
    const [text] = processor.batch_decode(out.slice(null, [promptLen, null]), { skip_special_tokens: true });
    const decode_ms = t2 - (firstTokenAt ?? t2);
    return {
      text,
      image_size: [image.width, image.height],
      prompt_tokens: promptLen,
      new_tokens: nTokens,
      preprocess_ms: t1 - t0,
      first_token_ms: (firstTokenAt ?? t2) - t1,
      decode_ms,
      tok_per_s: nTokens > 1 ? (nTokens - 1) / (decode_ms / 1000) : null,
      elapsed_ms: t2 - t0,
    };
  }

  return { model, device, dtype, load_ms, recognize };
}
