// node --test browser_worker/test/*.test.mjs   (ort_cdn.js: where browsers fetch ORT's .wasm)
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { ortWasmPaths, quietOrt, transformersWasmPaths, TRANSFORMERS_ORT_VERSION } from "../ort_cdn.js";

const lock = JSON.parse(readFileSync(new URL("../package-lock.json", import.meta.url)));

test("onnxruntime-web's .wasm comes from jsDelivr at the loaded runtime's version", async () => {
  const ort = await import("../node_modules/onnxruntime-web/dist/ort.all.min.mjs");
  const v = lock.packages["node_modules/onnxruntime-web"].version;
  assert.equal(ortWasmPaths(ort.env), `https://cdn.jsdelivr.net/npm/onnxruntime-web@${v}/dist/`);
  assert.throws(() => ortWasmPaths({}), /version/);
});

test("transformers.js's own onnxruntime: its reported version, else the pinned one from the lock", () => {
  const pinned = lock.packages["node_modules/@huggingface/transformers/node_modules/onnxruntime-web"].version;
  assert.equal(TRANSFORMERS_ORT_VERSION, pinned);

  const { mjs, wasm } = transformersWasmPaths(undefined);
  assert.equal(wasm, `https://cdn.jsdelivr.net/npm/onnxruntime-web@${pinned}/dist/ort-wasm-simd-threaded.asyncify.wasm`);
  assert.ok(mjs.endsWith("/ort-wasm-simd-threaded.asyncify.mjs"));
  assert.ok(transformersWasmPaths({ versions: { web: "9.9.9" } }).wasm.includes("onnxruntime-web@9.9.9/"));
});

test("no module points ORT at local .wasm any more", () => {
  for (const f of ["router.js", "layout.js", "script.js", "kraken.js", "nemotron.js", "ocr.js"]) {
    const src = readFileSync(new URL(`../${f}`, import.meta.url), "utf8");
    assert.ok(!/wasmPaths\s*=\s*(new URL|\{\s*mjs: new URL)/.test(src), `${f} still serves .wasm itself`);
    assert.ok(src.includes("./ort_cdn.js"), `${f} doesn't use ort_cdn.js`);
  }
});

test("quietOrt keeps ONNX Runtime to errors", () => {
  const env = { logLevel: "warning" };
  quietOrt(env);
  assert.equal(env.logLevel, "error");
});
