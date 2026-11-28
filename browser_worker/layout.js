// PP-DocLayoutV3 layout detection in the browser: a port of
// OcrRunner.LayoutModel (lib/ocr_runner/layout_model.ex).
//
// The ONNX graph (model_server/scripts/export_layout_onnx.py) takes the
// decoded page as uint8 RGB pixels [1, H, W, 3] and does its own resize and
// normalisation, so all we do with pixels is draw the image to a canvas. It
// returns per-query class scores, normalised boxes and reading-order votes;
// `postprocess` and `dedupe` turn those into regions exactly as the Elixir
// module does. The coordinator hosts the file at /models/layout/.
//
//   await loadLayout("wasm", "/models/layout/pp_doclayout_v3_fp16.onnx")
//   const { width, height, regions } = await detect(imageBitmap)
//   // regions: [{bbox: [x1, y1, x2, y2] in image pixels, label, score, order}]
import * as ort from "./node_modules/onnxruntime-web/dist/ort.all.min.mjs";

ort.env.wasm.wasmPaths = new URL("./node_modules/onnxruntime-web/dist/", import.meta.url).href;

export const MODEL_NAME = "PP-DocLayoutV3";
const MAX_DETECTIONS = 300;

// PaddleX label_list, index-aligned with the model's 25 class scores.
export const RAW_LABELS = [
  "abstract", "algorithm", "aside_text", "chart", "content", "display_formula",
  "doc_title", "figure_title", "footer", "footer_image", "footnote",
  "formula_number", "header", "header_image", "image", "inline_formula",
  "number", "paragraph_title", "reference", "reference_content", "seal",
  "table", "text", "vertical_text", "vision_footnote",
];

// Normalised, pipeline-facing labels (LayoutModel @label_map).
const LABEL_MAP = {
  abstract: "text", content: "toc", display_formula: "formula", inline_formula: "formula",
  doc_title: "title", paragraph_title: "heading", figure_title: "caption",
  footer_image: "footer", header_image: "header", vision_footnote: "footnote",
  number: "page_number", reference_content: "reference",
};
export const labelFor = (raw) => LABEL_MAP[raw] ?? raw;

// Table or table of contents? Same rule as OcrRunner.TableKind: a table/toc
// region counts when score >= 0.9, it covers >= 8% of the page and text
// regions cover < 50% of it. Returns "table", "toc" or null.
const TEXT_LABELS = new Set(["text", "title", "heading", "reference", "footnote", "aside_text", "vertical_text"]);
export function tableKind({ width, height, regions }) {
  const page = width * height;
  if (!(page > 0)) return null;
  const texts = regions.filter((r) => TEXT_LABELS.has(r.label)).map((r) => r.bbox);
  const frac = { table: 0, toc: 0 };
  for (const r of regions) {
    if ((r.label !== "table" && r.label !== "toc") || r.score < 0.9) continue;
    const a = area(r.bbox);
    if (a / page < 0.08) continue;
    if (texts.reduce((s, t) => s + Math.max(0, inter(r.bbox, t)), 0) / a >= 0.5) continue;
    frac[r.label] += a / page;
  }
  if (frac.table === 0 && frac.toc === 0) return null;
  return frac.toc >= frac.table ? "toc" : "table";
}

let session, device_, url_;

// device: "wasm" (the default: ~1.3 s a page, and it leaves the GPU to the
// OCR model) or "webgpu". onnxruntime-web 1.31's WebGPU MaxPool lacks
// ceil_mode, which this graph uses, so WebGPU falls back to WASM on first use.
export async function loadLayout(device = "wasm", url = "/models/layout/pp_doclayout_v3_fp16.onnx") {
  const t0 = performance.now();
  url_ = url;
  try {
    session = await ort.InferenceSession.create(url, { executionProviders: [device] });
    device_ = device;
  } catch (e) {
    if (device === "wasm") throw e;
    await useWasm();
  }
  return { device: device_, load_ms: performance.now() - t0 };
}

async function useWasm() {
  session = await ort.InferenceSession.create(url_, { executionProviders: ["wasm"] });
  device_ = "wasm";
}

export const layoutDevice = () => device_;

// Image (ImageBitmap / <img> / OffscreenCanvas) -> uint8 RGB NHWC tensor.
export function toTensor(img) {
  const w = img.width, h = img.height;
  const canvas = new OffscreenCanvas(w, h);
  const ctx = canvas.getContext("2d", { willReadFrequently: true });
  ctx.drawImage(img, 0, 0);
  const rgba = ctx.getImageData(0, 0, w, h).data;
  const rgb = new Uint8Array(w * h * 3);
  for (let i = 0, j = 0; i < rgba.length; i += 4, j += 3) {
    rgb[j] = rgba[i]; rgb[j + 1] = rgba[i + 1]; rgb[j + 2] = rgba[i + 2];
  }
  return new ort.Tensor("uint8", rgb, [1, h, w, 3]);
}

// Regions in the model's reading order, in the image's pixel coordinates.
export async function detect(img, { threshold = 0.3 } = {}) {
  const t0 = performance.now();
  const input = { [session.inputNames[0]]: toTensor(img) };
  let out;
  try {
    out = await session.run(input);
  } catch (e) {
    if (device_ === "wasm") throw e;
    await useWasm();
    out = await session.run(input);
  }
  const [scores, boxes, votes] = session.outputNames.map((n) => out[n].data);
  const regions = dedupe(postprocess(scores, boxes, votes, img.width, img.height, threshold),
                         img.width, img.height);
  return {
    width: img.width, height: img.height, model: MODEL_NAME, device: device_,
    elapsed_ms: Math.round((performance.now() - t0) * 10) / 10,
    regions: regions.map((r, i) => ({
      bbox: r.bbox.map(roundHalfEven), label: r.label, score: Math.round(r.score * 1e4) / 1e4, order: i,
    })),
  };
}

// LayoutModel.postprocess/5: every (query, class) pair scoring >= threshold,
// best 300, ordered by the query's rank in ascending order votes; boxes scaled
// to the page, clipped, and dropped if under 2 px. Flat typed arrays in:
// scores [300*25], boxes [300*4] (normalised x1 y1 x2 y2), votes [300].
export function postprocess(scores, boxes, votes, w, h, threshold = 0.3) {
  const n = RAW_LABELS.length, queries = votes.length;
  const rank = new Map(
    Array.from(votes, (v, q) => [v, q]).sort((a, b) => a[0] - b[0]).map(([, q], r) => [q, r]));
  const hits = [];
  for (let q = 0; q < queries; q++)
    for (let c = 0; c < n; c++) {
      const s = scores[q * n + c];
      if (s >= threshold) hits.push([s, q, c]);
    }
  // Math.fround: scale in f32 like torch/Nx do, so boxes match to the bit
  const f = Math.fround, clamp = (v, max) => Math.max(0, Math.min(v, max));
  return hits
    .sort((a, b) => b[0] - a[0]).slice(0, MAX_DETECTIONS)
    .sort((a, b) => rank.get(a[1]) - rank.get(b[1]))
    .flatMap(([score, q, c]) => {
      const x1 = clamp(f(boxes[q * 4] * w), w), y1 = clamp(f(boxes[q * 4 + 1] * h), h);
      const x2 = clamp(f(boxes[q * 4 + 2] * w), w), y2 = clamp(f(boxes[q * 4 + 3] * h), h);
      if (x2 - x1 < 2 || y2 - y1 < 2) return [];
      const raw = RAW_LABELS[c];
      return [{ bbox: [x1, y1, x2, y2], raw_label: raw, label: labelFor(raw), score }];
    });
}

// LayoutModel.dedupe/4: greedy NMS keeping reading order among survivors.
export function dedupe(regions, w, h, { iouThr = 0.7, containThr = 0.8, pageConf = 0.5 } = {}) {
  const page = w * h;
  const kept = [];
  regions
    .map((r, i) => [r, i])
    .filter(([r]) => !(r.score < pageConf && area(r.bbox) > 0.8 * page))
    .sort((a, b) => b[0].score - a[0].score)
    .forEach(([r, i]) => {
      const ok = kept.every(([k]) =>
        iou(r.bbox, k.bbox) <= iouThr &&
        !(r.raw_label === k.raw_label && ioMin(r.bbox, k.bbox) > containThr));
      if (ok) kept.push([r, i]);
    });
  return kept.sort((a, b) => a[1] - b[1]).map(([r]) => r);
}

const area = ([x1, y1, x2, y2]) => (x2 - x1) * (y2 - y1);
const inter = ([ax1, ay1, ax2, ay2], [bx1, by1, bx2, by2]) =>
  Math.max(0, Math.min(ax2, bx2) - Math.max(ax1, bx1)) * Math.max(0, Math.min(ay2, by2) - Math.max(ay1, by1));
export const iou = (a, b) => { const i = inter(a, b); return i <= 0 ? 0 : i / (area(a) + area(b) - i); };
const ioMin = (a, b) => { const s = Math.min(area(a), area(b)); return s > 0 ? inter(a, b) / s : 0; };

// Python's round(): ties to even.
export function roundHalfEven(x) {
  const f = Math.floor(x), d = x - f;
  return d > 0.5 ? f + 1 : d < 0.5 ? f : f % 2 === 0 ? f : f + 1;
}
