// The page router (router/model/router_uint8.onnx) in the browser.
// A port of OcrRunner.RouterModel: letterbox -> uint8 NHWC tensor -> run -> decode.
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

export async function classify(img, quality) {
  const t0 = performance.now();
  const input = letterbox(img, quality);
  const t1 = performance.now();
  const out = await session.run({ [session.inputNames[0]]: input });
  const t2 = performance.now();
  return { ...decode(out), preprocess_ms: t1 - t0, infer_ms: t2 - t1, elapsed_ms: t2 - t0 };
}

// Same rules as RouterModel.decode/2.
function decode(out) {
  const probs = {};
  for (const o of spec.outputs) {
    const v = Array.from(out[o.name].data);
    probs[o.name] = o.type === "binary" ? v[0]
      : Object.fromEntries(o.classes.map((c, i) => [String(c), v[i]]));
  }
  const outs = Object.fromEntries(spec.outputs.map((o) => [o.name, o]));
  const top = (name) => Object.entries(probs[name]).reduce((a, b) => (b[1] > a[1] ? b : a));
  const hasText = probs.has_text >= (outs.has_text.threshold ?? 0.5);
  const thr = outs.scripts.threshold;
  const cands = Object.entries(probs.scripts).filter(([c]) => c !== "none");
  let scripts;
  if (!hasText) scripts = ["none"];
  else {
    const passing = cands.filter(([, p]) => p >= thr).map(([c]) => c);
    scripts = passing.length ? outs.scripts.classes.filter((c) => passing.includes(c))
      : [cands.reduce((a, b) => (b[1] > a[1] ? b : a))[0]];
  }
  const [material, material_p] = top("material");
  const [layout, layout_p] = top("layout");
  const [o, orientation_p] = top("orientation");
  const orientation = Number(o);
  const rotate = orientation !== 0 && orientation_p >= 0.9 && !scripts.includes("hebrew") ? orientation : 0;
  return { probs, scripts, has_text: hasText, material, material_p, layout, layout_p,
           orientation, orientation_p, rotate,
           rotated_text: probs.rotated_text >= (outs.rotated_text.threshold ?? 0.5) };
}
