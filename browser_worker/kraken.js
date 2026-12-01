// Kraken in the browser: kraken 7.2's default page OCR (blla baseline
// segmentation, then a CTC line recogniser, here PP-OCRv6 medium) with both
// networks exported to ONNX (run here with onnxruntime-web) and everything
// between them, the line finding, dewarping, CTC decoding and BiDi, in
// kocr/: kraken's own Python, made torch-free, run with Pyodide.
//
//   const ocr = await loadKraken({ device: "webgpu" })
//   const { text, lines, ...timings } = await ocr.recognize(blob, { rtl: true })
//
// The image is read at the size given (the routes ask for 2000 px, the size
// the evals measured). Steps, alternating JS (networks) and Python (geometry):
//   prep_seg -> blla.onnx -> segment + prep_lines -> rec.onnx per line -> decode
import * as ort from "./node_modules/onnxruntime-web/dist/ort.webgpu.bundle.min.mjs";

export const MODEL = "tpendragon/kraken-ppocrv6-medium-ONNX";
// the Hub commit the evals measured (local files ignore it)
export const REVISION = "8eb1182a7a6adf05d4b38a9e18817cff1e8f31a3";
export const PYODIDE = "314.0.8";
export const RUNTIME = `onnxruntime-web@1.31.1+pyodide@${PYODIDE}`;
const PYODIDE_URL = `https://cdn.jsdelivr.net/pyodide/v${PYODIDE}/full/`;
const PACKAGES = ["numpy", "scipy", "scikit-image", "shapely", "Pillow"];
const KOCR_FILES = ["__init__.py", "pipeline.py", "segmentation.py", "bidi/__init__.py", "bidi/_data.py"];
// Python side: holds the page between calls, so only arrays cross over.
const BRIDGE = `
import json, numpy as np, kocr
_s = {}
def start(rgba, w, h, seg_meta, codec):
    img = np.frombuffer(rgba.to_py(), np.uint8).reshape(h, w, 4)[:, :, :3].copy()
    _s.clear()
    _s.update(img=img, seg_meta=json.loads(seg_meta), codec=kocr.load_codec(json.loads(codec)))
    return np.ascontiguousarray(kocr.prep_seg(img), np.float32)
def lines(heat, shape, rtl):
    h = np.frombuffer(heat.to_py(), np.float32).reshape(list(shape))
    _s["rtl"] = bool(rtl)
    _s["lines"] = kocr.segment(_s["img"], h, _s["rtl"], seg_meta=_s["seg_meta"])
    _s["ts"] = kocr.prep_lines(_s["img"], _s["lines"])
    return len(_s["ts"])
def line_tensor(i):
    t = _s["ts"][i]
    return None if t is None else np.ascontiguousarray(t[None], np.float32)
def finish(bufs, shapes):
    # a line with no input tensor comes as an empty array with shape [0, 0]
    logits = [None if s[0] == 0 else np.frombuffer(b.to_py(), np.float32).reshape(list(s))
              for b, s in zip(bufs, shapes)]
    out = kocr.decode(logits, _s["codec"], _s["rtl"], lines=_s["lines"])
    _s.clear()
    def pts(p): return [[int(round(x)), int(round(y))] for x, y in p]
    return json.dumps({"text": out["text"], "raw_text": out["raw_text"],
                       "lines": [{"text": l["text"], "baseline": pts(l["baseline"]),
                                  "boundary": pts(l["boundary"])} for l in out["lines"]]},
                      ensure_ascii=False)
`;

async function modelBase(localOnly) {
  const local = new URL(`./models/${MODEL}/`, import.meta.url).href;
  if (localOnly) return local;
  const here = await fetch(`${local}blla.json`, { method: "HEAD" }).then((r) => r.ok, () => false);
  return here ? local : `https://huggingface.co/${MODEL}/resolve/${REVISION}/`;
}

async function loadPython(pyodideUrl) {
  const { loadPyodide } = await import(/* @vite-ignore */ `${pyodideUrl}pyodide.mjs`);
  const py = await loadPyodide({ indexURL: pyodideUrl });
  await py.loadPackage(PACKAGES);
  py.FS.mkdirTree("/kraken/kocr/bidi");
  for (const f of KOCR_FILES) {
    const src = await (await fetch(new URL(`./kocr/${f}`, import.meta.url))).text();
    py.FS.writeFile(`/kraken/kocr/${f}`, src);
  }
  py.runPython("import sys; sys.path.insert(0, '/kraken')");
  py.FS.writeFile("/kraken/kbridge.py", BRIDGE);
  return { py, bridge: py.pyimport("kbridge") };
}

// A numpy array from Python as an owned Float32Array plus its shape.
function fromNumpy(proxy) {
  const buf = proxy.getBuffer("f32");
  try {
    return { data: new Float32Array(buf.data), shape: Array.from(buf.shape) };
  } finally {
    buf.release();
    proxy.destroy();
  }
}

// Turn a page `rotate` degrees off upright back to upright (as nemotron.js).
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

function rgbaOf(bmp) {
  const c = new OffscreenCanvas(bmp.width, bmp.height);
  const ctx = c.getContext("2d");
  ctx.drawImage(bmp, 0, 0);
  return ctx.getImageData(0, 0, bmp.width, bmp.height).data;
}

/**
 * `device` is where the line recogniser runs ("webgpu" or "wasm"); the
 * segmentation net always runs on wasm (its LSTMs aren't WebGPU ops).
 */
export async function loadKraken({ device = "webgpu", localOnly = true, base, pyodideUrl = PYODIDE_URL } = {}) {
  const t0 = performance.now();
  base ??= await modelBase(localOnly);
  ort.env.wasm.wasmPaths = new URL("./node_modules/onnxruntime-web/dist/", import.meta.url).href;
  const [segMeta, codec, python] = await Promise.all([
    fetch(`${base}blla.json`).then((r) => r.text()),
    fetch(`${base}ppocr_medium.codec.json`).then((r) => r.text()),
    loadPython(pyodideUrl),
  ]);
  const opts = (ep) => ({ executionProviders: ep, graphOptimizationLevel: "all" });
  const seg = await ort.InferenceSession.create(`${base}blla.onnx`, opts(["wasm"]));
  const rec = await ort.InferenceSession.create(`${base}ppocr_medium.onnx`,
    opts(device === "webgpu" ? ["webgpu", "wasm"] : ["wasm"]));
  const load_ms = performance.now() - t0;
  const { bridge } = python;

  async function recognize(src, { rtl = false, rotate = 0 } = {}) {
    const t0 = performance.now();
    const bmp = await upright(src, rotate);
    const x = fromNumpy(bridge.start(rgbaOf(bmp), bmp.width, bmp.height, segMeta, codec));
    const t1 = performance.now();
    const heat = (await seg.run({ image: new ort.Tensor("float32", x.data, x.shape) })).heatmap;
    const t2 = performance.now();
    const n = bridge.lines(heat.data, heat.dims, rtl);
    const t3 = performance.now();
    // one line per call, as kraken does (padding a batch changes the logits)
    const bufs = [], shapes = [];
    for (let i = 0; i < n; i++) {
      const p = bridge.line_tensor(i);
      if (p === undefined || p === null) { bufs.push(new Float32Array(0)); shapes.push([0, 0]); continue; }
      const t = fromNumpy(p);
      const out = (await rec.run({ line: new ort.Tensor("float32", t.data, t.shape) })).logits;
      // N x C x 1 x T -> C x T
      bufs.push(await out.getData());
      shapes.push([out.dims[1], out.dims[3]]);
      out.dispose?.();
    }
    const t4 = performance.now();
    const r = JSON.parse(bridge.finish(bufs, shapes));
    const t5 = performance.now();
    return {
      text: r.text, display_text: r.raw_text, lines: r.lines, image_size: [bmp.width, bmp.height],
      // no tokens: lines read, so the bench and worker logs have a count
      new_tokens: r.lines.length, prompt_tokens: 0, first_token_ms: 0, tok_per_s: null,
      prep_ms: t1 - t0, seg_net_ms: t2 - t1, seg_post_ms: t3 - t2, rec_ms: t4 - t3, decode_ms: t5 - t4,
      elapsed_ms: t5 - t0,
    };
  }
  return { model: MODEL, runtime: RUNTIME, device, dtype: "fp32", load_ms, recognize };
}
