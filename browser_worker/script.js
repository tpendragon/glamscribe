// The crop-level script + orientation classifier (router/model/script_crops.onnx)
// in the browser: tile the page into 224 px windows at 1600 px and 800 px (as
// OcrRunner.ScriptModel.windows/2 and router/script_infer.py do) and run them
// as one batch. The coordinator votes. See router/SCRIPT_MODEL.md.
import * as ort from "./node_modules/onnxruntime-web/dist/ort.all.min.mjs";

ort.env.wasm.wasmPaths = new URL("./node_modules/onnxruntime-web/dist/", import.meta.url).href;

let session, spec;

// modelBase: where script_labels.json and script_crops.onnx are served (the
// coordinator hosts them next to the page router at /models/router/).
export async function loadScript(device = "wasm", modelBase = "/models/router/") {
  spec = await (await fetch(modelBase + "script_labels.json")).json();
  session = await ort.InferenceSession.create(modelBase + spec.model, { executionProviders: [device] });
  return session;
}

// Window offsets along one axis: stride = size, last window flush with the edge.
export function tiles(n, size) {
  if (n <= size) return [0];
  const k = Math.ceil(n / size);
  return Array.from({ length: k }, (_, i) => Math.floor((i * (n - size)) / (k - 1) + 0.5));
}

// All windows of the page as one uint8 NHWC tensor, fine scale first, row-major.
export function windows(img, w = spec.windows) {
  const size = w.size;
  const crops = [];
  for (const side of w.scales) {
    const s = side / Math.max(img.width, img.height);
    const nw = Math.max(1, Math.round(img.width * s)), nh = Math.max(1, Math.round(img.height * s));
    const cw = Math.max(nw, size), ch = Math.max(nh, size);
    const canvas = new OffscreenCanvas(cw, ch);
    const ctx = canvas.getContext("2d", { willReadFrequently: true });
    ctx.fillStyle = `rgb(${w.pad_rgb.join(",")})`;
    ctx.fillRect(0, 0, cw, ch);
    ctx.imageSmoothingEnabled = true;
    ctx.imageSmoothingQuality = "medium";
    ctx.drawImage(img, 0, 0, nw, nh);
    const rgba = ctx.getImageData(0, 0, cw, ch).data;
    for (const y of tiles(ch, size)) for (const x of tiles(cw, size)) crops.push([rgba, cw, x, y]);
  }
  const out = new Uint8Array(crops.length * size * size * 3);
  let j = 0;
  for (const [rgba, cw, x, y] of crops)
    for (let r = y; r < y + size; r++)
      for (let c = x, i = (r * cw + x) * 4; c < x + size; c++, i += 4) {
        out[j++] = rgba[i]; out[j++] = rgba[i + 1]; out[j++] = rgba[i + 2];
      }
  return new ort.Tensor("uint8", out, [crops.length, size, size, 3]);
}

// The model's per-window outputs ({script: [[14]], orientation: [[4]]}): the
// coordinator votes on them (OcrRunner.ScriptModel.aggregate/3 via
// OcrRunner.RawClassification), so the decision rules live in one place.
export async function classify(img) {
  const t0 = performance.now();
  const input = windows(img);
  const out = await session.run({ [session.inputNames[0]]: input });
  const n = input.dims[0];
  const rows = (t) => Array.from({ length: n }, (_, i) => Array.from(t.data.subarray(i * t.dims[1], (i + 1) * t.dims[1])));
  return { script: rows(out.script), orientation: rows(out.orientation), elapsed_ms: performance.now() - t0 };
}
