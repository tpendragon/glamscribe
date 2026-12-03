// Where browsers fetch onnxruntime-web's WebAssembly (15-30 MB a file): the
// jsDelivr CDN, not the coordinator, so volunteers' downloads don't cost the
// site egress. jsDelivr sends CORS and Cross-Origin-Resource-Policy headers,
// so it works on the cross-origin-isolated worker page, and caches for a year.
// The version comes from the loaded runtime itself, so the .wasm always
// matches the JavaScript glue, whichever copy a browser has cached.

// transformers.js bundles its own onnxruntime-web build (package-lock.json:
// node_modules/@huggingface/transformers/node_modules/onnxruntime-web); the
// fallback for when its env doesn't report a version
export const TRANSFORMERS_ORT_VERSION = "1.31.0-dev.20260914-8d85527a0";

export const cdnBase = (version) => `https://cdn.jsdelivr.net/npm/onnxruntime-web@${version}/dist/`;

// for `ort.env.wasm.wasmPaths`, from that runtime's `ort.env`
export function ortWasmPaths(ortEnv) {
  const version = ortEnv?.versions?.web;
  if (!version) throw new Error("onnxruntime-web didn't report its version");
  return cdnBase(version);
}

// ONNX Runtime warns, on every model load, about graph nodes it can't
// pre-compute on the CPU for WebGPU and node placement: harmless, but Firefox
// prints each with a stack trace. Errors still show. Set before a session is
// created (the level is read when the runtime starts).
export function quietOrt(ortEnv) {
  ortEnv.logLevel = "error";
}

// transformers.js's runtime (its JSEP-less asyncify build, as the bundle expects)
export function transformersWasmPaths(onnxEnv) {
  const base = cdnBase(onnxEnv?.versions?.web || TRANSFORMERS_ORT_VERSION);
  return { mjs: base + "ort-wasm-simd-threaded.asyncify.mjs", wasm: base + "ort-wasm-simd-threaded.asyncify.wasm" };
}
