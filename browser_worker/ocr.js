// OCR with a vision-language model in the browser via transformers.js.
// Used by worker.js (volunteer worker) and bench/bench_ocr.html (benchmark).
//
//   const ocr = await loadOcr({ model: "tpendragon/LightOnOCR-3-1B-ONNX", device: "webgpu", dtype: "q4" })
//   const { text, ...timings } = await ocr.recognize(imageBlob, { maxSide: 1024 })
import {
  AutoProcessor, AutoModelForImageTextToText, RawImage, TextStreamer, StoppingCriteria, env,
} from "./node_modules/@huggingface/transformers/dist/transformers.js"; // self-contained bundle (includes onnxruntime-web)
import { transformersWasmPaths, quietOrt } from "./ort_cdn.js";

export const RUNTIME = "transformers.js@4.3.2";

// Model files: served from ./models/ when present (the spike downloads them
// there), otherwise straight from the Hugging Face CDN.
export function configure({ localOnly = true } = {}) {
  // A path, not a full URL: transformers.js 4.3.2 skips its local-file probe
  // when localModelPath starts with http(s):, and then can't find the tokenizer.
  env.localModelPath = new URL("./models/", import.meta.url).pathname;
  env.allowLocalModels = true;
  env.allowRemoteModels = !localOnly;
  // ORT's .wasm from jsDelivr, matching the bundle's onnxruntime (ort_cdn.js)
  env.backends.onnx.wasm.wasmPaths = transformersWasmPaths(env.backends.onnx);
  quietOrt(env.backends.onnx);
}

// Per-model conventions (prompts match lib/glam_scribe/models.ex).
// `imageFirst`: the processor's argument order — Qwen-style processors (GLM)
// take (text, image), Pixtral-style ones (LightOnOCR) take (image, text).
// `pipeline` is the name results are submitted under; `dtype` is the
// quantization that works on WebGPU (LightOn's q4f16 outputs "!!!!", so q4).
// The coordinator only sends a page to a browser when the router picked that
// browser pipeline for it, so this lists only the routable browser pipelines
// (GlamScribe.Models.browser_pipelines/0); bench-only models are in
// bench/models.js.
// priv/prompts/chandra_ocr.txt (keep in sync)
const CHANDRA_PROMPT = "OCR this image to HTML.\n\nOnly use these tags ['math', 'br', 'i', 'b', 'u', 'del', 'sup', 'sub', 'table', 'tr', 'td', 'p', 'th', 'div', 'pre', 'h1', 'h2', 'h3', 'h4', 'h5', 'ul', 'ol', 'li', 'input', 'a', 'span', 'img', 'hr', 'tbody', 'small', 'caption', 'strong', 'thead', 'big', 'code', 'chem'], and these attributes ['class', 'colspan', 'rowspan', 'display', 'checked', 'type', 'border', 'value', 'style', 'href', 'alt', 'align', 'data-bbox', 'data-label'].\n\nGuidelines:\n* Inline math: Surround math with <math>...</math> tags. Math expressions should be rendered in KaTeX-compatible LaTeX. Use display for block math.\n* Tables: Use colspan and rowspan attributes to match table structure.\n* Formatting: Maintain consistent formatting with the image, including spacing, indentation, subscripts/superscripts, and special characters.\n* Images: Include a description of any images in the alt attribute of an <img> tag. Do not fill out the src property. Describe in detail inside the div tag. Also convert charts to high fidelity data, and convert diagrams to mermaid.\n* Forms: Mark checkboxes and radio buttons properly.\n* Text: join lines together properly into paragraphs using <p>...</p> tags.  Use <br> tags for line breaks within paragraphs, but only when absolutely necessary to maintain meaning.\n* Chemistry: Use <chem>...</chem> tags for chemical formulas with reactive SMILES.\n* Lists: Preserve indents and proper list markers.\n* Use the simplest possible HTML structure that accurately represents the content of the block.\n* Make sure the text is accurate and easy for a human to read and interpret.  Reading order should be correct and natural.";

export const MODELS = {
  // Our q4 export of LightOnOCR-3-4B (preset 4b, LinearAttention prefill).
  // Its decoder's weights are split over two files. Routed only Japanese
  // woodblock pages (0.104 vs 0.134 for the accurate pick); ~12 GB peak at 1024 px.
  "tpendragon/LightOnOCR-3-4B-ONNX": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-4b", dtype: { webgpu: "q4", wasm: "q4" },
    externalData: { decoder_model_merged: 2, embed_tokens: 1, vision_encoder: 1 },
    // the Hub commit with the last-token-logits decoder (a new URL, so a cached
    // earlier decoder isn't reused)
    revision: "f8f3020263fce298978ba3cb3e20c4d4d7c8b026",
    label: "LightOnOCR-3 4B (~12 GB memory)",
  },
  // Our q4 export of Chandra OCR 2 (preset chandra2; a Qwen3.5-4B fine-tune,
  // LinearAttention prefill). Text prompt = priv/prompts/chandra_ocr.txt;
  // answers in HTML, which the coordinator turns into text.
  "tpendragon/chandra-ocr-2-ONNX": {
    prompt: CHANDRA_PROMPT, imageFirst: false,
    pipeline: "browser-chandra2", dtype: { webgpu: "q4", wasm: "q4" },
    // its HTML (a data-bbox per block) takes ~2000 tokens on a full page
    maxNewTokens: 4096,
    // DRY on repeats of 8+ tokens, as natively (GlamScribe.Models.chandra_dry/0):
    // greedy decoding loops on some pages until the token limit
    dry: { multiplier: 0.8, allowedLength: 8 },
    externalData: { decoder_model_merged: 2, embed_tokens: 1, vision_encoder: 1 },
    // a read above this that keeps failing on the GPU is retried at this size
    // (worker.js); 1.2 MP is the size its earlier eval run (165) measured
    fallbackPixels: 1_200_000,
    // the Hub commit with the image encoder without its cross-image mask
    // (model_server/scripts/drop_vision_mask.py; same readings, the encoder
    // ~3x faster). A pinned revision changes every file's URL, so the files
    // that didn't change move to the new URLs in a browser's cache
    // (carryCache) instead of downloading again.
    revision: "7e5ca64f9648c0ab382d1fccd80f815730551996",
    carryFrom: { revision: "d907bef4a05d51bef8aa4f85f6f894ace470ad3f", changed: ["onnx/vision_encoder_q4.onnx"] },
    label: "Chandra OCR 2 (~12 GB memory)",
  },
  // Our q4 export of NVIDIA Nemotron 3.5 Parse (nemotron_export.py). Not a
  // transformers.js model: `runner: "nemotron"` loads nemotron.js
  // (onnxruntime-web). It reads the whole page at up to 2048x1664 and
  // answers in tagged blocks the coordinator turns into text.
  "tpendragon/Nemotron-3.5-Parse-ONNX": {
    runner: "nemotron",
    pipeline: "browser-nemotron", dtype: { webgpu: "q4", wasm: "q4" },
    maxNewTokens: 8192,
    label: "Nemotron Parse 0.6B (~470 MB download, ~3 GB memory)",
  },
  // Kraken 7.2 (blla baselines) with the PP-OCRv6 medium line recogniser,
  // both networks in ONNX (export scripts in the Hub repo) and kraken's
  // geometry in Python (kocr/, on Pyodide). Not a transformers.js model:
  // `runner: "kraken"` loads kraken.js. Reads letter for letter, line by
  // line, on the image as fetched (routes ask for 2000 px).
  "tpendragon/kraken-ppocrv6-medium-ONNX": {
    runner: "kraken",
    pipeline: "browser-kraken-ppocr", dtype: { webgpu: "fp32", wasm: "fp32" },
    label: "Kraken PP-OCRv6, manuscripts (~110 MB download, ~3 GB memory)",
  },
  // Our q4 export (model_server/scripts/export_lighton3_onnx.py (preset 1b)): the
  // LightOnOCR-2-1B graphs with LightOnOCR-3-1B's weights swapped in.
  "tpendragon/LightOnOCR-3-1B-ONNX": {
    prompt: "", imageFirst: true,
    pipeline: "browser-lighton3-1b", dtype: { webgpu: "q4", wasm: "q4" },
    // a dense page (a newspaper, a table) takes up to ~6000 tokens, more with
    // the grounding prompt's box per block: 2048 cut them off mid-page. A
    // read stuck in a loop is stopped early (repeatsAtEnd), not run to this.
    maxNewTokens: 8192,
    // the Hub commit with the last-token-logits decoder (a new URL, so a cached
    // earlier decoder isn't reused)
    revision: "04312e4143550a31f7cc920e37facb94ea3eba9d",
    label: "LightOnOCR-3 1B (~4 GB memory)",
  },
};

// Layout labels whose regions hold text to read (GlamScribe.Layout.text_label?/1).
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

// Whether the last `span` generated tokens (`ids` from `start`) are one block
// of at most `maxPeriod` tokens over and over: greedy decoding stuck in a
// loop, which would otherwise run to the token limit (8192 tokens, minutes
// of a volunteer's GPU). Text that repeats legitimately varies within that
// span (a table's rows differ in their numbers), but for a run of identical
// rows, which stops a read early only once it is this long.
export function repeatsAtEnd(ids, start = 0, span = 1024, maxPeriod = 128) {
  return loopPeriod(ids, start, span, maxPeriod) > 0;
}

// the repeating block's length (repeatsAtEnd), or 0
function loopPeriod(ids, start, span, maxPeriod) {
  const n = ids.length;
  if (n - start < span) return 0;
  for (let p = 1; p <= maxPeriod; p++) {
    let k = 0;
    while (k < span - p && ids[n - 1 - k] === ids[n - 1 - k - p]) k++;
    if (k >= span - p) return p;
  }
  return 0;
}

// Where to cut a read that ended in a loop (repeatsAtEnd): after the loop's
// first block, so the text keeps what was read and one copy of what it
// repeated. `ids.length` when it didn't loop.
export function loopCut(ids, start = 0, span = 1024, maxPeriod = 128) {
  const p = loopPeriod(ids, start, span, maxPeriod);
  if (!p) return ids.length;
  let i = ids.length - 1 - p;
  while (i - 1 >= start && ids[i - 1] === ids[i - 1 + p]) i--;
  return i + p;
}

// Whether a read looped from its first token (one copy of the loop is all
// there is): a GPU computing garbage picks the same token every step (NaN
// logits give "!", token 0; a WebGPU adapter read a page of English print
// as "热线", 1024 times). The coordinator refuses such a reading
// (GlamScribe.Quality.stuck?/2).
export function stuckFromStart(ids, start = 0, span = 1024, maxPeriod = 128) {
  const cut = loopCut(ids, start, span, maxPeriod);
  return cut < ids.length && cut - start <= maxPeriod;
}

// generate()'s stopping criterion: stop a looping read (checked every 64 tokens)
function loopStop(promptLen) {
  const Stop = class extends StoppingCriteria {
    _call(input_ids) {
      return input_ids.map((ids) => (ids.length - promptLen) % 64 === 0 && repeatsAtEnd(ids, promptLen));
    }
  };
  return new Stop();
}

// Whether a logits array holds a NaN. Some GPUs (a WebGPU driver or adapter
// bug, or an fp16 overflow) compute NaN logits for every step; greedy
// decoding then picks token 0 each time (transformers.js's argmax never
// finds a value greater than NaN), which is "!" in the Qwen tokenizers, and
// the loop check (repeatsAtEnd) only stops it after 1024 tokens, cut to a
// reading of "!" (GlamScribe.Quality.degenerate?/1 on the coordinator).
export function hasNaN(data) {
  for (let i = 0; i < data.length; i++) if (data[i] !== data[i]) return true;
  return false;
}

// A logits processor and a stopping criterion that end a read at its first
// NaN logits, instead of minutes of "!" (`seen.nan` says it happened).
export function nanWatch() {
  const seen = { nan: false };
  const processor = (inputIds, logits) => {
    for (let b = 0; b < inputIds.length && !seen.nan; b++) if (hasNaN(logits[b].data)) seen.nan = true;
    return logits;
  };
  const Stop = class extends StoppingCriteria {
    _call(input_ids) { return input_ids.map(() => seen.nan); }
  };
  return { seen, processor, stop: new Stop() };
}

// How much a whole page grows at most when the library's image is smaller
// than the read wants: a 750 px newspaper read as is leaves 6 px letters,
// under the vision encoder's patch size, and the model invents the text.
// Region crops keep their size (that's what the region benches measured).
export const MAX_UPSCALE = 2;

// The factor that fits a `w` x `h` image in `maxSide` and `maxPixels`,
// enlarging a smaller one by at most `upscale`.
export function imageScale(w, h, maxSide, maxPixels = Infinity, upscale = 1) {
  return Math.min(upscale, maxSide / Math.max(w, h), Math.sqrt(maxPixels / (w * h)));
}

// DRY ("don't repeat yourself"), llama.cpp's repetition sampler, for greedy
// decoding: a token that would extend a repeat of the text so far by its
// L-th token (L >= allowedLength) loses multiplier * base^(L - allowedLength)
// from its logit. A match can't span a sequence breaker (newline, colon,
// quote, asterisk), so structure that legitimately repeats (Chandra's HTML
// tags) isn't penalized. Chandra loops greedily on some pages (a verb
// paradigm in an Arabic-script grammar), as it does natively without DRY.
export const DRY_DEFAULTS = { multiplier: 0.8, base: 1.75, allowedLength: 2, maxExponent: 40 };

// {token: penalty} for the next token after `ids` (generated tokens only).
// Z-array of the reversed sequence: z[k] is how many of the last tokens
// recur ending k tokens back, and the token that followed them there is the
// one that would extend the repeat.
export function dryPenalties(ids, breakers = new Set(), opts = {}) {
  const { multiplier, base, allowedLength, maxExponent } = { ...DRY_DEFAULTS, ...opts };
  const n = ids.length, out = new Map();
  if (n < allowedLength) return out;
  const r = new Array(n);
  for (let i = 0; i < n; i++) r[i] = ids[n - 1 - i];
  // a match is no longer than the run since the last breaker
  let run = 0;
  while (run < n && !breakers.has(r[run])) run++;
  if (run < allowedLength) return out;
  const z = new Int32Array(n);
  for (let k = 1, l = 0, rr = 0; k < n; k++) {
    let v = k < rr ? Math.min(rr - k, z[k - l]) : 0;
    while (k + v < n && r[v] === r[k + v]) v++;
    z[k] = v;
    if (k + v > rr) { l = k; rr = k + v; }
  }
  for (let k = 1; k < n; k++) {
    const len = Math.min(z[k], run);
    const next = r[k - 1];
    if (len < allowedLength || breakers.has(next)) continue;
    const p = multiplier * Math.pow(base, Math.min(len - allowedLength, maxExponent));
    if (p > (out.get(next) ?? 0)) out.set(next, p);
  }
  return out;
}

// The vocabulary's sequence breakers: tokens whose text has one of `chars`.
export function dryBreakers(tokenizer, chars = ["\n", ":", '"', "*"]) {
  const ids = new Set();
  const vocab = tokenizer.get_vocab?.() ?? tokenizer.model?.vocab ?? {};
  const entries = vocab instanceof Map ? vocab.entries() : Object.entries(vocab);
  for (const [, id] of entries) {
    const text = tokenizer.decode([Number(id)]);
    if (chars.some((c) => text.includes(c))) ids.add(Number(id));
  }
  return ids;
}

// A logits processor for generate(): DRY over the tokens generated after
// the prompt's `promptLen`.
export function dryProcessor(promptLen, breakers, opts) {
  return (inputIds, logits) => {
    for (let b = 0; b < inputIds.length; b++) {
      const ids = inputIds[b].slice(promptLen).map(Number);
      const data = logits[b].data;
      for (const [tok, p] of dryPenalties(ids, breakers, opts)) data[tok] -= p;
    }
    return logits;
  };
}

// Move `model`'s files cached under an earlier pinned revision `from` to
// revision `to`'s URLs, except the `changed` ones, so pinning a commit that
// changes one small file doesn't download the rest again. `cache`: a Cache
// (transformers.js's, by default). Returns how many files moved.
export async function carryCache(model, from, to, changed = [], cache = null) {
  if (!cache) {
    if (typeof caches === "undefined" || !env.useBrowserCache) return 0;
    cache = await caches.open(env.cacheKey);
  }
  const base = (rev) => `${env.remoteHost.replace(/\/+$/, "")}/${model}/resolve/${encodeURIComponent(rev)}/`;
  const [old, now] = [base(from), base(to)];
  let moved = 0;
  for (const req of await cache.keys()) {
    const url = typeof req === "string" ? req : req.url;
    if (!url.startsWith(old)) continue;
    const file = url.slice(old.length);
    if (!changed.includes(file) && !(await cache.match(now + file))) {
      const res = await cache.match(url);
      if (res) { await cache.put(now + file, res); moved++; }
    }
    await cache.delete(url);
  }
  return moved;
}

// `bufferCache`: ORT WebGPU storage-buffer cache mode ("bucket" is ORT's
// default; "lazyRelease" frees a run's buffers when it ends, so varying input
// sizes, as in region mode, don't pile up cached buffers).
export async function loadOcr({ model, device = "webgpu", dtype = "q4f16", localOnly = true, progress, bufferCache }) {
  configure({ localOnly });
  const t0 = performance.now();
  // `revision` pins a Hub commit (local files ignore it)
  const revision = MODELS[model]?.revision;
  const carry = MODELS[model]?.carryFrom;
  if (carry && !localOnly) {
    // a failure here costs only a download
    await carryCache(model, carry.revision, revision, carry.changed).catch(() => 0);
  }
  const processor = await AutoProcessor.from_pretrained(model, revision ? { revision } : {});
  const vlm = await AutoModelForImageTextToText.from_pretrained(model, {
    device, dtype, progress_callback: progress, ...(revision ? { revision } : {}),
    // GLM-OCR-ONNX's config.json only declares external-data files for the
    // fp32/fp16 graphs, so without this the q4/q4f16 weights (*.onnx_data)
    // are never fetched ("Module.MountedFiles is not available").
    // Graphs keep their weights in one data file unless they're over 2 GB
    // (the 4B decoder: <graph>.onnx_data, _data_1); `externalData` says how many.
    use_external_data_format: MODELS[model]?.externalData ?? 1,
    ...(bufferCache && device === "webgpu"
      ? { session_options: { extra: { ep: { webgpuexecutionprovider: { storageBufferCacheMode: bufferCache } } } } }
      : {}),
  });
  const load_ms = performance.now() - t0;
  let breakers; // DRY's sequence breakers, found on first use

  // how long each of the model's graphs runs per read (stage_ms in a
  // result): the image encoder, the embeddings, and the decoder's first
  // call (the prompt, "prefill") apart from the rest (one call a token)
  let calls = {};
  for (const [name, session] of Object.entries(vlm.sessions || {})) {
    const run = session.run.bind(session);
    session.run = async (...args) => {
      const t = performance.now();
      try { return await run(...args); } finally { (calls[name] ??= []).push(performance.now() - t); }
    };
  }
  const stages = () => {
    const sum = (xs = []) => Math.round(xs.reduce((a, b) => a + b, 0));
    const dec = calls.decoder_model_merged || [];
    const out = { vision_encoder: sum(calls.vision_encoder), embed_tokens: sum(calls.embed_tokens),
                  prefill: Math.round(dec[0] || 0), decode: sum(dec.slice(1)), decode_calls: Math.max(0, dec.length - 1) };
    calls = {};
    return out;
  };

  // Scale so the longest side is `maxSide` px (a small whole page grows, up
  // to MAX_UPSCALE; see imageScale). The vision encoder's cost
  // grows with the square of the patch count, so this is the main speed knob.
  // `rotate` is how far the page is off upright (the router's answer: 0, 90,
  // 180 or 270); we turn it back clockwise by 360 - rotate, like the Elixir
  // pipeline does.
  // `src` is a Blob or an ImageBitmap; `crop` an optional [x1, y1, x2, y2] in
  // its pixels (region mode reads layout regions from the full-size image).
  // `maxPixels` also caps the area: memory follows the patch count squared
  // (and a WASM heap never shrinks), so a big crop must not cost more than a
  // page, while a long narrow text line still gets its full `maxSide`.
  async function toRawImage(src, maxSide, rotate = 0, crop = null, maxPixels = Infinity) {
    const bmp = src instanceof Blob ? await createImageBitmap(src) : src;
    const [x1, y1, x2, y2] = crop || [0, 0, bmp.width, bmp.height];
    const sw = x2 - x1, sh = y2 - y1;
    const s = imageScale(sw, sh, maxSide, maxPixels, crop ? 1 : MAX_UPSCALE);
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

  async function recognize(blob, { maxSide = 1024, maxNewTokens = MODELS[model]?.maxNewTokens ?? 2048,
                                   rotate = 0, crop = null, maxPixels = Infinity, dry = MODELS[model]?.dry ?? null,
                                   // another prompt than the model's own (benches: LightOnOCR-3's "grounding")
                                   prompt: promptOverride = null } = {}) {
    const t0 = performance.now();
    calls = {};
    const image = await toRawImage(blob, maxSide, rotate, crop, maxPixels);
    const { imageFirst } = MODELS[model], promptText = promptOverride ?? MODELS[model].prompt;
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
    const promptLen = inputs.input_ids.dims.at(-1);
    // DRY: the model's `dry` settings, or the caller's (false: off)
    // (the NaN check first, on the model's own logits)
    const nan = nanWatch();
    const logits_processor = [nan.processor,
      ...(dry ? [dryProcessor(promptLen, (breakers ??= dryBreakers(processor.tokenizer)), dry)] : [])];
    const out = await vlm.generate({ ...inputs, max_new_tokens: maxNewTokens, do_sample: false, streamer,
                                     stopping_criteria: [loopStop(promptLen), nan.stop], logits_processor });
    const t2 = performance.now();

    // a read stopped in a loop keeps one copy of what it repeated
    const ids = out.tolist()[0], cut = loopCut(ids, promptLen);
    const [text] = cut < ids.length
      ? [processor.tokenizer.decode(ids.slice(promptLen, cut), { skip_special_tokens: true })]
      : processor.batch_decode(out.slice(null, [promptLen, null]), { skip_special_tokens: true });
    const decode_ms = t2 - (firstTokenAt ?? t2);
    return {
      text,
      image_size: [image.width, image.height],
      prompt_tokens: promptLen,
      new_tokens: nTokens,
      ...(cut < ids.length ? { looped: true } : {}),
      // looped from the first token: the GPU computed garbage (the
      // coordinator refuses it)
      ...(stuckFromStart(ids, promptLen) ? { stuck: true } : {}),
      // stopped by the token limit, not by the model: the text is cut off
      // (the coordinator has a page this dense read again in tiles)
      ...(cut === ids.length && nTokens >= maxNewTokens ? { truncated: true } : {}),
      // the GPU computed NaN: the text is garbage (the coordinator refuses it)
      ...(nan.seen.nan ? { nan_logits: true } : {}),
      preprocess_ms: t1 - t0,
      first_token_ms: (firstTokenAt ?? t2) - t1,
      decode_ms,
      tok_per_s: nTokens > 1 ? (nTokens - 1) / (decode_ms / 1000) : null,
      elapsed_ms: t2 - t0,
      stage_ms: stages(),
    };
  }

  // Region mode: read each text region of a layout separately, cropped from
  // the full-size image at up to `cropMax` px (like PageProcessor's region
  // tiers), and join the texts in reading order. `regions` are layout.js
  // regions in `bitmap`'s pixels. Container regions (holding two or more
  // other text regions) are skipped, or their text would be read twice. A
  // page with no text regions is read whole. Returns the regions with text.
  // `cropPixels` caps each crop's area (see toRawImage); `pageMax` is the
  // long side for the whole-page fallback. `readAll`: read every region as
  // given (a dense page's tiles, worker.js), not just the layout's text ones.
  async function recognizeRegions(bitmap, regions,
      { cropMax = 1540, cropPixels = 1024 * 1024, pageMax = 1024, maxNewTokens = 1024, pad = 4, readAll = false } = {}) {
    const t0 = performance.now();
    const toRead = readAll ? new Set(regions) : readableRegions(regions);
    if (!toRead.size) {
      const r = await recognize(bitmap, { maxSide: pageMax, maxNewTokens: 2048 });
      return { text: r.text, regions: regions.map((x) => ({ ...x, text: null })), new_tokens: r.new_tokens,
               elapsed_ms: performance.now() - t0, whole_page: true, ...(r.nan_logits ? { nan_logits: true } : {}),
               ...(r.stuck ? { stuck: true } : {}),
               ...(r.truncated ? { truncated: true } : {}) };
    }
    const out = [];
    // (stuck: every region read stuck from its first token)
    let tokens = 0, nanLogits = false, truncated = false, stuck = true;
    for (const r of [...regions].sort((a, b) => a.order - b.order)) {
      if (!toRead.has(r)) { out.push({ ...r, text: null }); continue; }
      const [x1, y1, x2, y2] = r.bbox;
      const crop = [Math.max(0, x1 - pad), Math.max(0, y1 - pad),
                    Math.min(bitmap.width, x2 + pad), Math.min(bitmap.height, y2 + pad)].map(Math.round);
      const res = await recognize(bitmap, { maxSide: cropMax, maxPixels: cropPixels, maxNewTokens, crop });
      tokens += res.new_tokens;
      nanLogits ||= !!res.nan_logits;
      truncated ||= !!res.truncated;
      stuck &&= !!res.stuck;
      out.push({ ...r, text: res.text.trim(), ms: Math.round(res.elapsed_ms), new_tokens: res.new_tokens });
    }
    const text = out.map((r) => r.text).filter(Boolean).join("\n\n");
    return { text, regions: out, new_tokens: tokens, elapsed_ms: performance.now() - t0,
             ...(nanLogits ? { nan_logits: true } : {}), ...(truncated ? { truncated: true } : {}),
             ...(stuck ? { stuck: true } : {}) };
  }

  // let the model go: its sessions' GPU buffers aren't freed by garbage
  // collection, so a worker that switches models must call this (each
  // undisposed copy kept ~750 MB on a Mac, outside the browser's RSS)
  const dispose = () => vlm.dispose();
  return { model, device, dtype, load_ms, recognize, recognizeRegions, dispose };
}
