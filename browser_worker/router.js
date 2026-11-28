// The page router (router/model/router_uint8.onnx) in the browser.
// A port of OcrRunner.RouterModel's preprocessing: letterbox -> uint8 NHWC tensor -> run.
// The raw head outputs go to the coordinator, which decodes them.
import * as ort from "./node_modules/onnxruntime-web/dist/ort.all.min.mjs";

// ORT's .wasm files live next to this module's node_modules, wherever it's served.
ort.env.wasm.wasmPaths = new URL("./node_modules/onnxruntime-web/dist/", import.meta.url).href;

const SIZE = 512;
let session, spec;

// device: "wasm" or "webgpu". modelBase: where labels.json and
// router_uint8.onnx are served — the coordinator hosts them at /models/router/
// (the benchmark server uses /router/model/).
export async function loadRouter(device = "wasm", modelBase = "/models/router/") {
  spec = await (await fetch(modelBase + "labels.json")).json();
  session = await ort.InferenceSession.create(modelBase + "router_uint8.onnx", {
    executionProviders: [device],
  });
  return session;
}

// Letterbox an <img>/ImageBitmap onto a white 512x512 canvas, the same
// geometry as RouterModel.preprocess/2: scale = 512/max(w,h), rounded size,
// floor offsets. `quality` is the canvas smoothing quality ("low" ~ bilinear).
export function letterbox(img, quality = "high") {
  const w = img.width, h = img.height;
  const s = SIZE / Math.max(w, h);
  const nw = Math.max(1, Math.round(w * s)), nh = Math.max(1, Math.round(h * s));
  const canvas = new OffscreenCanvas(SIZE, SIZE);
  const ctx = canvas.getContext("2d", { willReadFrequently: true });
  ctx.fillStyle = "#fff";
  ctx.fillRect(0, 0, SIZE, SIZE);
  ctx.imageSmoothingEnabled = true;
  ctx.imageSmoothingQuality = quality;
  ctx.drawImage(img, Math.floor((SIZE - nw) / 2), Math.floor((SIZE - nh) / 2), nw, nh);
  const rgba = ctx.getImageData(0, 0, SIZE, SIZE).data;
  // RGBA -> RGB bytes (NHWC); normalization happens inside the graph.
  const rgb = new Uint8Array(SIZE * SIZE * 3);
  for (let i = 0, j = 0; i < rgba.length; i += 4, j += 3) {
    rgb[j] = rgba[i]; rgb[j + 1] = rgba[i + 1]; rgb[j + 2] = rgba[i + 2];
  }
  return new ort.Tensor("uint8", rgb, [1, SIZE, SIZE, 3]);
}

// The model's raw head outputs ({scripts: [14], material: [7], ...}): the
// coordinator decodes them (OcrRunner.RawClassification), so the decision
// rules live in one place.
export async function classify(img, quality) {
  const t0 = performance.now();
  const input = letterbox(img, quality);
  const t1 = performance.now();
  const out = await session.run({ [session.inputNames[0]]: input });
  const t2 = performance.now();
  const heads = Object.fromEntries(spec.outputs.map((o) => [o.name, Array.from(out[o.name].data)]));
  return { heads, preprocess_ms: t1 - t0, infer_ms: t2 - t1, elapsed_ms: t2 - t0 };
}
