// Nemotron 3.5 Parse in the browser: our hand-written ONNX export
// (nemotron_export.py) run with onnxruntime-web directly; transformers.js
// has no class for RadioMBartPrefixForCausalLM, so preprocessing and the
// greedy loop are here. Only the tokenizer comes from transformers.js.
//
//   const ocr = await loadNemotron({ device: "webgpu" })
//   const { text, raw, ...timings } = await ocr.recognize(blob, { maxNewTokens: 8192 })
import * as ort from "./node_modules/onnxruntime-web/dist/ort.webgpu.bundle.min.mjs";
import { ortWasmPaths, quietOrt } from "./ort_cdn.js";
import { AutoTokenizer, env } from "./node_modules/@huggingface/transformers/dist/transformers.js";

export const MODEL = "tpendragon/Nemotron-3.5-Parse-ONNX";
export const RUNTIME = "onnxruntime-web@1.31.1";
// "</s><s><predict_bbox><predict_classes><output_markdown><predict_text_in_pic>"
const PROMPT_IDS = [2, 0, 50004, 50008, 50001, 50009];
const EOS = 2, LAYERS = 10;
const MEAN = [0.48145466, 0.4578275, 0.40821073], STD = [0.26862954, 0.26130258, 0.27577711];

// Fit in 2048x1664 (HxW), never upscale; int truncation like the reference.
function targetSize(W, H) {
  let nh = H, nw = W;
  if (nh > 2048) { nh = 2048; nw = Math.trunc(2048 * (W / H)); }
  if (nw > 1664) { nw = 1664; nh = Math.trunc(1664 / (W / H)); }
  return [nw, nh];
}

// Position-grid resampling as two matrices (see nemotron_export.py):
// pos = wy @ grid(128x128) @ wx^T, wy = sample(rows, h) @ resize(128 -> content rows).
function resizeWeights(source, target, area) {
  const m = new Float64Array(target * source);
  if (area) {
    for (let i = 0; i < target; i++) {
      const a = Math.floor(i * source / target), b = Math.floor(((i + 1) * source + target - 1) / target);
      for (let j = a; j < b; j++) m[i * source + j] = 1 / (b - a);
    }
    return m;
  }
  const scale = source / target, support = Math.max(scale, 1);
  for (let i = 0; i < target; i++) {
    const c = (i + 0.5) * scale - 0.5;
    let sum = 0;
    for (let j = 0; j < source; j++) { const w = Math.max(0, 1 - Math.abs(c - j) / support); m[i * source + j] = w; sum += w; }
    for (let j = 0; j < source; j++) m[i * source + j] /= sum;
  }
  return m;
}
function posMatrix(count, content, area) {
  const target = Math.floor((content + 15) / 16);
  const r = resizeWeights(128, target, area);
  const out = new Float32Array(count * 128);
  for (let i = 0; i < count; i++) {
    const start = i * 16, extent = Math.min(Math.max(content - start, 0), 16);
    const c = Math.min(Math.max((Math.min(start + 0.5 * extent, content) / content) * target - 0.5, 0), target - 1);
    const c0 = Math.floor(c), c1 = Math.min(c0 + 1, target - 1), wt = c - c0;
    for (let j = 0; j < 128; j++) out[i * 128 + j] = (1 - wt) * r[c0 * 128 + j] + wt * r[c1 * 128 + j];
  }
  return out;
}

async function preprocess(src) {
  const bmp = src instanceof Blob ? await createImageBitmap(src) : src;
  const [w, h] = targetSize(bmp.width, bmp.height);
  const ph = Math.ceil(h / 16) * 16, pw = Math.ceil(w / 64) * 64;
  const canvas = new OffscreenCanvas(pw, ph);
  const ctx = canvas.getContext("2d");
  ctx.fillStyle = "#fff"; ctx.fillRect(0, 0, pw, ph);
  ctx.imageSmoothingQuality = "high";
  ctx.drawImage(bmp, 0, 0, w, h);
  const { data } = ctx.getImageData(0, 0, pw, ph);
  const rows = ph / 16, cols = pw / 16;
  const patches = new Float32Array(rows * cols * 768);
  for (let r = 0; r < rows; r++) for (let c = 0; c < cols; c++) {
    const base = (r * cols + c) * 768;
    for (let y = 0; y < 16; y++) for (let x = 0; x < 16; x++) {
      const p = ((r * 16 + y) * pw + c * 16 + x) * 4;
      for (let ch = 0; ch < 3; ch++) patches[base + ch * 256 + y * 16 + x] = (data[p + ch] / 255 - MEAN[ch]) / STD[ch];
    }
  }
  const area = Math.min(Math.ceil(h / 16), Math.ceil(w / 16)) === 1;
  return { patches, rows, cols, wy: posMatrix(rows, h, area), wx: posMatrix(cols, w, area), size: [w, h] };
}

// Turn a page `rotate` degrees off upright back to upright (clockwise by
// 360 - rotate, as ocr.js and the Elixir pipeline do).
async function upright(src, rotate) {
  const bmp = src instanceof Blob ? await createImageBitmap(src) : src;
  const fix = (360 - rotate) % 360;
  if (!fix) return bmp;
  const quarter = fix === 90 || fix === 270;
  const cw = quarter ? bmp.height : bmp.width, ch = quarter ? bmp.width : bmp.height;
  const canvas = new OffscreenCanvas(cw, ch);
  const ctx = canvas.getContext("2d");
  ctx.translate(cw / 2, ch / 2);
  ctx.rotate((fix * Math.PI) / 180);
  ctx.drawImage(bmp, -bmp.width / 2, -bmp.height / 2);
  return canvas.transferToImageBitmap();
}

// Model files: ./models/<id>/ when served there; otherwise (unless
// `localOnly`) the published build on the Hugging Face CDN.
async function modelBase(localOnly) {
  const local = new URL(`./models/${MODEL}/`, import.meta.url).href;
  if (localOnly) return local;
  const here = await fetch(`${local}config.json`, { method: "HEAD" }).then((r) => r.ok, () => false);
  return here ? local : `https://huggingface.co/${MODEL}/resolve/main/`;
}

export async function loadNemotron({ device = "webgpu", dtype = "q4", localOnly = true, base } = {}) {
  const t0 = performance.now();
  base ??= await modelBase(localOnly);
  ort.env.wasm.wasmPaths = ortWasmPaths(ort.env);
  quietOrt(ort.env);
  env.localModelPath = new URL("./models/", import.meta.url).pathname;
  env.allowLocalModels = true; env.allowRemoteModels = !localOnly;
  const tokenizer = await AutoTokenizer.from_pretrained(MODEL);
  const ep = device === "webgpu" ? ["webgpu"] : ["wasm"];
  // dtype: "q4" for all graphs, or per graph like {"vision_encoder": "q8"} (others q4)
  const dt = (name) => (typeof dtype === "string" ? dtype : dtype[name] || "q4");
  const open = async (name, extra = {}) => {
    const sfx = dt(name) === "fp32" ? "" : `_${dt(name)}`;
    return ort.InferenceSession.create(`${base}onnx/${name}${sfx}.onnx`, {
      executionProviders: ep, graphOptimizationLevel: "all",
      ...(sfx ? { externalData: [{ path: `${name}${sfx}.onnx_data`, data: `${base}onnx/${name}${sfx}.onnx_data` }] } : {}),
      ...extra,
    });
  };
  const present = Array.from({ length: LAYERS }, (_, i) => [`present.${i}.key`, `present.${i}.value`]).flat();
  const gpuOut = device === "webgpu";
  const vision = await open("vision_encoder");
  const embed = await open("embed_tokens");
  const decoder = await open("decoder_model_merged",
    gpuOut ? { preferredOutputLocation: Object.fromEntries(present.map((n) => [n, "gpu-buffer"])) } : {});
  const load_ms = performance.now() - t0;

  // `text` is the model's raw tagged output: the coordinator turns it into
  // text (GlamScribe.PageProcessor.nemotron_text/1), so that logic lives once.
  async function recognize(blob, { maxNewTokens = 8192, rotate = 0 } = {}) {
    const t0 = performance.now();
    const pre = await preprocess(await upright(blob, rotate));
    const t1 = performance.now();
    const v = await vision.run({
      patches: new ort.Tensor("float32", pre.patches, [pre.rows * pre.cols, 768]),
      pos_wy: new ort.Tensor("float32", pre.wy, [pre.rows, 128]),
      pos_wx: new ort.Tensor("float32", pre.wx, [pre.cols, 128]),
    });
    const img = v.image_embeds; // [1, M, 1024] on CPU
    const t2 = performance.now();
    const pe = (await embed.run({ input_ids: new ort.Tensor("int64", BigInt64Array.from(PROMPT_IDS.map(BigInt)), [1, PROMPT_IDS.length]) })).inputs_embeds;
    const M = img.dims[1], T = M + PROMPT_IDS.length;
    const x0 = new Float32Array(T * 1024);
    x0.set(img.data, 0); x0.set(pe.data, M * 1024);
    let x = new ort.Tensor("float32", x0, [1, T, 1024]);
    let past = {};
    for (let i = 0; i < LAYERS; i++) for (const kv of ["key", "value"])
      past[`past_key_values.${i}.${kv}`] = new ort.Tensor("float32", new Float32Array(0), [1, 8, 0, 64]);
    const out = [];
    let firstTokenAt = null;
    for (let step = 0; step < maxNewTokens; step++) {
      // additive causal mask [T, P+T]: prefill needs the triangle, a decode step a row of zeros
      const T1 = x.dims[1], S = step === 0 ? T1 : T + step;
      const bias = new Float32Array(T1 * S);
      if (step === 0) for (let i = 0; i < T1; i++) bias.fill(-Infinity, i * S + i + 1, (i + 1) * S);
      const r = await decoder.run({ inputs_embeds: x, attention_bias: new ort.Tensor("float32", bias, [T1, S]), ...past });
      const logits = r.logits.data;
      let best = 0, bv = -Infinity;
      for (let j = 0; j < logits.length; j++) if (logits[j] > bv) { bv = logits[j]; best = j; }
      firstTokenAt ??= performance.now();
      for (const t of Object.values(past)) if (t.location === "gpu-buffer") t.dispose();
      past = {};
      for (let i = 0; i < LAYERS; i++) for (const kv of ["key", "value"]) past[`past_key_values.${i}.${kv}`] = r[`present.${i}.${kv}`];
      if (best === EOS) break;
      out.push(best);
      x = (await embed.run({ input_ids: new ort.Tensor("int64", BigInt64Array.of(BigInt(best)), [1, 1]) })).inputs_embeds;
    }
    for (const t of Object.values(past)) if (t.location === "gpu-buffer") t.dispose();
    const t3 = performance.now();
    const raw = tokenizer.decode(out, { skip_special_tokens: true });
    const decode_ms = t3 - firstTokenAt;
    return {
      text: raw, raw, image_size: pre.size, prompt_tokens: T, new_tokens: out.length,
      preprocess_ms: t1 - t0, vision_ms: t2 - t1, first_token_ms: firstTokenAt - t1, decode_ms,
      tok_per_s: out.length > 1 ? (out.length - 1) / (decode_ms / 1000) : null, elapsed_ms: t3 - t0,
    };
  }
  // (GPU buffers aren't garbage collected: see ocr.js's dispose)
  const dispose = () => Promise.all([vision, embed, decoder].map((s) => s.release()));
  return { model: MODEL, runtime: RUNTIME, device, dtype, load_ms, recognize, dispose };
}
