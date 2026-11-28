// The crop-level script + orientation classifier (router/model/script_crops.onnx)
// in the browser. A port of OcrRunner.ScriptModel / router/script_infer.py:
// tile the page into 224 px windows at 1600 px and 800 px, run them as one
// batch, and vote. See router/SCRIPT_MODEL.md.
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

// The vote, same rules as OcrRunner.ScriptModel.aggregate/3.
export function aggregate(sp, op, s = spec) {
  const classes = s.outputs.script, orients = s.outputs.orientation, v = s.vote;
  const none = classes.indexOf("none");
  const kept = [];
  sp.forEach((p, i) => { const t = 1 - p[none]; if (t >= v.text_min) kept.push([t, p, op[i]]); });
  const base = { text_windows: kept.length, windows: sp.length };
  if (kept.length < v.min_text_windows)
    return { ...base, has_text: false, scripts: ["none"], shares: {}, orientation: 0, orientation_p: 0,
             orientation_votes: 0, rotate: 0 };
  const wsum = kept.reduce((a, [t]) => a + t, 0);
  const share = classes.map(() => 0);
  for (const [t, p] of kept) {
    const z = p.reduce((a, x, i) => a + (i === none ? 0 : x), 0);
    p.forEach((x, i) => { if (i !== none) share[i] += (t * x) / z; });
  }
  const ranked = classes.map((c, i) => [c, share[i] / wsum]).filter(([c]) => c !== "none")
    .sort((a, b) => b[1] - a[1]);
  let crop = ranked.filter(([, x]) => x >= v.share_min).map(([c]) => c);
  if (!crop.length) crop = [ranked[0][0]];
  const lo = orients.map((_, k) => kept.reduce((a, [t, , o]) => a + t * Math.log(o[k] + 1e-6), 0));
  const mx = Math.max(...lo);
  const e = lo.map((x) => Math.exp(x - mx)), z = e.reduce((a, b) => a + b, 0);
  const k = e.indexOf(Math.max(...e));
  // the summed probability saturates; the share of windows voting for it is the confidence
  const argmax = (o) => o.indexOf(Math.max(...o));
  const votes = kept.reduce((acc, [t, , o]) => acc + (argmax(o) === k ? t : 0), 0) / wsum;
  const rotate = orients[k] !== 0 && votes >= v.rotate_votes ? orients[k] : 0;
  return {
    ...base, has_text: true, crop_scripts: crop,
    scripts: [...new Set(crop.flatMap((c) => (c === "kana" ? ["han", "kana"] : [c])))],
    shares: Object.fromEntries(ranked.slice(0, 4).filter(([, x]) => x >= 0.02).map(([c, x]) => [c, +x.toFixed(3)])),
    orientation: orients[k], orientation_p: +(e[k] / z).toFixed(3),
    orientation_votes: +votes.toFixed(3), rotate,
  };
}

export async function classify(img) {
  const t0 = performance.now();
  const input = windows(img);
  const out = await session.run({ [session.inputNames[0]]: input });
  const n = input.dims[0];
  const rows = (t) => Array.from({ length: n }, (_, i) => Array.from(t.data.subarray(i * t.dims[1], (i + 1) * t.dims[1])));
  const r = aggregate(rows(out.script), rows(out.orientation));
  return { ...r, elapsed_ms: performance.now() - t0 };
}
