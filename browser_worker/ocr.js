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
  // The 0.8B with its linear-attention prefill rewritten so WebGPU can run it
  // (model_server/scripts/chunk_gdn_prefill.py): chunked matmuls, or the fused
  // com.microsoft.LinearAttention op. Benchmark only.
  "ocr-runner/LightOnOCR-3-0.8B-ONNX-chunked": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-3 0.8B (chunked prefill)",
  },
  "ocr-runner/LightOnOCR-3-0.8B-ONNX-linattn": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-3 0.8B (LinearAttention prefill)",
  },
  // Our q4 export of LightOnOCR-3-4B (preset 4b, LinearAttention prefill).
  // Its decoder's weights are split over two files. Routed only Japanese
  // woodblock pages (0.104 vs 0.134 for the accurate pick); ~18 GB peak.
  "ocr-runner/LightOnOCR-3-4B-ONNX": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-4b", dtype: { webgpu: "q4", wasm: "q4" },
    externalData: { decoder_model_merged: 2, embed_tokens: 1, vision_encoder: 1 },
    label: "LightOnOCR-3 4B (~18 GB memory)",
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

// Layout labels whose regions hold text to read (OcrRunner.Layout.text_label?/1).
export const TEXT_LABELS = new Set(("text vertical_text title doc_title paragraph_title heading caption table " +
  "formula header footer page_number number footnote aside_text reference reference_content toc algorithm " +
  "abstract content figure_title").split(" "));

// The regions worth reading: text labels, at least 8 px each way, and not a
// container of two or more other text regions (PP-DocLayout sometimes returns
// a block and its paragraphs).
export function readableRegions(regions, tol = 6) {
  const text = regions.filter((r) => TEXT_LABELS.has(r.label) &&
    r.bbox[2] - r.bbox[0] >= 8 && r.bbox[3] - r.bbox[1] >= 8);
  const inside = (a, b) => a[0] >= b[0] - tol && a[1] >= b[1] - tol && a[2] <= b[2] + tol && a[3] <= b[3] + tol;
  return new Set(text.filter((r) => text.filter((o) => o !== r && inside(o.bbox, r.bbox)).length < 2));
}

export async function loadOcr({ model, device = "webgpu", dtype = "q4f16", localOnly = true, progress }) {
  configure({ localOnly });
  const t0 = performance.now();
  const processor = await AutoProcessor.from_pretrained(model);
  const vlm = await AutoModelForImageTextToText.from_pretrained(model, {
    device, dtype, progress_callback: progress,
    // GLM-OCR-ONNX's config.json only declares external-data files for the
    // fp32/fp16 graphs, so without this the q4/q4f16 weights (*.onnx_data)
    // are never fetched ("Module.MountedFiles is not available").
    // Graphs keep their weights in one data file unless they're over 2 GB
    // (the 4B decoder: <graph>.onnx_data, _data_1); `externalData` says how many.
    use_external_data_format: MODELS[model]?.externalData ?? 1,
  });
  const load_ms = performance.now() - t0;

  // Downscale so the longest side is `maxSide` px. The vision encoder's cost
  // grows with the square of the patch count, so this is the main speed knob.
  // `rotate` is how far the page is off upright (the router's answer: 0, 90,
  // 180 or 270); we turn it back clockwise by 360 - rotate, like the Elixir
  // pipeline does.
  // `src` is a Blob or an ImageBitmap; `crop` an optional [x1, y1, x2, y2] in
  // its pixels (region mode reads layout regions from the full-size image).
  async function toRawImage(src, maxSide, rotate = 0, crop = null) {
    const bmp = src instanceof Blob ? await createImageBitmap(src) : src;
    const [x1, y1, x2, y2] = crop || [0, 0, bmp.width, bmp.height];
    const sw = x2 - x1, sh = y2 - y1;
    const s = Math.min(1, maxSide / Math.max(sw, sh));
    const w = Math.max(1, Math.round(sw * s)), h = Math.max(1, Math.round(sh * s));
    const fix = (360 - rotate) % 360;
    const quarter = fix === 90 || fix === 270;
    const cw = quarter ? h : w, ch = quarter ? w : h;
    const canvas = new OffscreenCanvas(cw, ch);
    const ctx = canvas.getContext("2d");
    ctx.imageSmoothingQuality = "high";
    ctx.translate(cw / 2, ch / 2);
    ctx.rotate((fix * Math.PI) / 180);
    ctx.drawImage(bmp, x1, y1, sw, sh, -w / 2, -h / 2, w, h);
    const { data } = ctx.getImageData(0, 0, cw, ch);
    return new RawImage(data, cw, ch, 4).rgb();
  }

  async function recognize(blob, { maxSide = 1024, maxNewTokens = 2048, rotate = 0, crop = null } = {}) {
    const t0 = performance.now();
    const image = await toRawImage(blob, maxSide, rotate, crop);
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

  // Region mode: read each text region of a layout separately, cropped from
  // the full-size image at up to `cropMax` px (like PageProcessor's region
  // tiers), and join the texts in reading order. `regions` are layout.js
  // regions in `bitmap`'s pixels. Container regions (holding two or more
  // other text regions) are skipped, or their text would be read twice. A
  // page with no text regions is read whole. Returns the regions with text.
  async function recognizeRegions(bitmap, regions, { cropMax = 1540, maxNewTokens = 1024, pad = 4 } = {}) {
    const t0 = performance.now();
    const toRead = readableRegions(regions);
    if (!toRead.size) {
      const r = await recognize(bitmap, { maxSide: cropMax, maxNewTokens: 2048 });
      return { text: r.text, regions: regions.map((x) => ({ ...x, text: null })), new_tokens: r.new_tokens,
               elapsed_ms: performance.now() - t0, whole_page: true };
    }
    const out = [];
    let tokens = 0;
    for (const r of [...regions].sort((a, b) => a.order - b.order)) {
      if (!toRead.has(r)) { out.push({ ...r, text: null }); continue; }
      const [x1, y1, x2, y2] = r.bbox;
      const crop = [Math.max(0, x1 - pad), Math.max(0, y1 - pad),
                    Math.min(bitmap.width, x2 + pad), Math.min(bitmap.height, y2 + pad)].map(Math.round);
      const res = await recognize(bitmap, { maxSide: cropMax, maxNewTokens, crop });
      tokens += res.new_tokens;
      out.push({ ...r, text: res.text.trim(), ms: Math.round(res.elapsed_ms), new_tokens: res.new_tokens });
    }
    const text = out.map((r) => r.text).filter(Boolean).join("\n\n");
    return { text, regions: out, new_tokens: tokens, elapsed_ms: performance.now() - t0 };
  }

  return { model, device, dtype, load_ms, recognize, recognizeRegions };
}
