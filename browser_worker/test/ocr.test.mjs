// node --test browser_worker/test/*.test.mjs   (ocr.js's pure helpers; no browser)
import { test } from "node:test";
import assert from "node:assert/strict";
const { dryPenalties, DRY_DEFAULTS, repeatsAtEnd, loopCut, stuckFromStart, MODELS, hasNaN, nanWatch } = await import("../ocr.js");

const { multiplier: m, base: b } = DRY_DEFAULTS;

test("DRY penalizes the token that would extend a repeat, more the longer it is", () => {
  // 1 2 3 9 1 2 3: the next 9 would repeat "1 2 3 9" (a match of 3)
  const p = dryPenalties([1, 2, 3, 9, 1, 2, 3]);
  assert.deepEqual([...p.keys()], [9]);
  assert.ok(Math.abs(p.get(9) - m * b ** (3 - 2)) < 1e-9);

  // a loop: "5 6" four times; 5 would extend a match of 6
  const loop = dryPenalties([5, 6, 5, 6, 5, 6, 5, 6]);
  assert.ok(Math.abs(loop.get(5) - m * b ** (6 - 2)) < 1e-9);
});

test("DRY leaves short or no repeats alone", () => {
  assert.equal(dryPenalties([1, 2, 3, 4]).size, 0);
  // a repeat of one token is under allowedLength 2
  assert.equal(dryPenalties([7, 8, 7]).size, 0);
  assert.equal(dryPenalties([]).size, 0);
});

test("a match doesn't span a sequence breaker, and breakers aren't penalized", () => {
  const br = new Set([0]);
  // 1 2 0 1 2 0 1 2: the match "1 2" stops at the breaker, and the next
  // token there is the breaker itself: nothing to penalize
  assert.equal(dryPenalties([1, 2, 0, 1, 2, 0, 1, 2], br).size, 0);
  // 4 1 2 0 4 1 2: match "4 1 2" (3), next would be breaker 0: not penalized
  assert.equal(dryPenalties([4, 1, 2, 0, 4, 1, 2], br).size, 0);
  // the run since the last breaker caps the match: 3 1 2 9 0 1 2 -> "1 2" (2)
  const p = dryPenalties([3, 1, 2, 9, 0, 1, 2], br);
  assert.ok(Math.abs(p.get(9) - m) < 1e-9);
});

test("a read stuck repeating one block is told apart from one that varies", () => {
  const prompt = [7, 7, 7];
  const block = Array.from({ length: 40 }, (_, i) => 100 + i);
  const loop = [...prompt, 1, 2, 3, ...Array(30).fill(block).flat()]; // 1200 repeated tokens
  assert.ok(repeatsAtEnd(loop, prompt.length));
  // one token apart: no longer one block over and over
  const varied = [...loop];
  varied[varied.length - 500] = 999;
  assert.ok(!repeatsAtEnd(varied, prompt.length));
  // a run shorter than the span, or a block longer than maxPeriod, isn't a loop
  assert.ok(!repeatsAtEnd([...prompt, ...Array(20).fill(block).flat()], prompt.length));
  assert.ok(!repeatsAtEnd(loop, prompt.length, 1024, 30));
  // works on BigInt ids, as generate() passes them
  assert.ok(repeatsAtEnd(loop.map(BigInt), prompt.length));
  // the prompt doesn't count toward the span
  assert.ok(!repeatsAtEnd(loop, loop.length - 1000));
});

test("LightOn 1B reads up to 8192 tokens: dense pages take ~6000", () => {
  assert.equal(MODELS["tpendragon/LightOnOCR-3-1B-ONNX"].maxNewTokens, 8192);
});

test("a looped read is cut after the first copy of its block", () => {
  const prompt = [7, 7, 7];
  const block = Array.from({ length: 40 }, (_, i) => 100 + i);
  // (the loop starts within what came before: 138, 139 begin its first copy)
  const read = [...prompt, 1, 2, 3, 138, 139];
  const loop = [...read, ...Array(30).fill(block).flat()];
  const cut = loopCut(loop, prompt.length);
  // what was read, then one copy of the repeated block, from where it began
  assert.deepEqual(loop.slice(prompt.length, cut), [1, 2, 3, 138, 139, ...block.slice(0, 38)]);
  // no loop: nothing cut
  const fine = [...prompt, ...Array.from({ length: 1500 }, (_, i) => i)];
  assert.equal(loopCut(fine, prompt.length), fine.length);
  // a read that is nothing but the loop keeps one block
  const all = [...prompt, ...Array(30).fill(block).flat()];
  assert.deepEqual(all.slice(prompt.length, loopCut(all, prompt.length)), block);
});

test("a GPU computing NaN reads 1024 copies of token 0 (\"!\"), cut to one: the loop check's \"!\" pages", () => {
  // greedy argmax over NaN logits is token 0 every step
  const prompt = [7, 7, 7];
  const bang = [...prompt, ...Array(1024).fill(0)];
  assert.ok(repeatsAtEnd(bang, prompt.length));
  assert.deepEqual(bang.slice(prompt.length, loopCut(bang, prompt.length)), [0]);
});

test("hasNaN finds a NaN anywhere in the logits; infinities aren't NaN", () => {
  assert.ok(hasNaN(new Float32Array([0, 1, NaN])));
  assert.ok(hasNaN(new Float32Array(4).fill(NaN)));
  assert.ok(!hasNaN(new Float32Array([0, -Infinity, Infinity, 3])));
  assert.ok(!hasNaN(new Float32Array(0)));
});

test("nanWatch stops a read at its first NaN logits, and leaves good ones alone", () => {
  const w = nanWatch();
  const good = [{ data: new Float32Array([1, 2, 3]) }];
  assert.equal(w.processor([[1n, 2n]], good), good);
  assert.deepEqual(w.stop._call([[1n, 2n]]), [false]);
  assert.equal(w.seen.nan, false);
  w.processor([[1n, 2n]], [{ data: new Float32Array([NaN, NaN, NaN]) }]);
  assert.equal(w.seen.nan, true);
  assert.deepEqual(w.stop._call([[1n, 2n, 0n]]), [true]);
});

test("a large page shrinks to the read's size; a small whole page grows, at most twofold", async () => {
  const { imageScale, MAX_UPSCALE } = await import("../ocr.js");
  // 4000 x 6000 at max side 2000: a third
  assert.equal(imageScale(4000, 6000, 2000), 2000 / 6000);
  // the area cap wins when it's tighter
  assert.equal(imageScale(2000, 2000, 2000, 1_000_000), 0.5);
  // a 749 x 1178 newspaper, read at 2000 px / 2.6 MP: grows to 2000 px
  assert.ok(Math.abs(imageScale(749, 1178, 2000, 2_600_000, MAX_UPSCALE) * 1178 - 2000) < 1e-9);
  // a tiny image grows only twofold
  assert.equal(imageScale(300, 400, 2000, Infinity, MAX_UPSCALE), 2);
  // without upscaling (region crops) a small image keeps its size
  assert.equal(imageScale(300, 400, 2000), 1);
});

test("a new pinned revision keeps the cached files that didn't change", async () => {
  const { carryCache } = await import("../ocr.js");
  const { env } = await import("../node_modules/@huggingface/transformers/dist/transformers.js");
  const host = env.remoteHost.replace(/\/+$/, "");
  const url = (rev, f) => `${host}/me/model/resolve/${rev}/${f}`;
  // a Cache API stand-in
  const store = new Map([
    [url("old", "onnx/decoder.onnx_data"), "weights"],
    [url("old", "onnx/vision.onnx"), "old graph"],
    [url("old", "config.json"), "config"],
    [url(  "other", "config.json"), "another revision"],
    [`${host}/someone/else/resolve/old/config.json`, "another model"],
  ]);
  const cache = {
    keys: async () => [...store.keys()].map((u) => ({ url: u })),
    match: async (u) => store.get(u),
    put: async (u, v) => void store.set(u, v),
    delete: async (u) => store.delete(u),
  };
  assert.equal(await carryCache("me/model", "old", "new", ["onnx/vision.onnx"], cache), 2);
  assert.equal(store.get(url("new", "onnx/decoder.onnx_data")), "weights");
  assert.equal(store.get(url("new", "config.json")), "config");
  // the changed file downloads again, and the old revision's entries are gone
  assert.equal(store.get(url("new", "onnx/vision.onnx")), undefined);
  assert.equal([...store.keys()].filter((u) => u.includes("/resolve/old/") && u.includes("me/model")).length, 0);
  assert.equal(store.get(url("other", "config.json")), "another revision");
  assert.equal(store.get(`${host}/someone/else/resolve/old/config.json`), "another model");
});

test("a read that looped from its first token is stuck; one that read first, or never looped, isn't", () => {
  const prompt = [7, 7, 7];
  // a WebGPU adapter's reading of a page of English: "热线" (token 105534) 1024 times
  assert.ok(stuckFromStart([...prompt, ...Array(1024).fill(105534)], prompt.length));
  // a short block from the first
  assert.ok(stuckFromStart([...prompt, ...Array(400).fill([5, 6, 8]).flat()], prompt.length));
  // a page read, then a loop at its end
  const read = Array.from({ length: 500 }, (_, i) => 1000 + i);
  assert.ok(!stuckFromStart([...prompt, ...read, ...Array(1100).fill(42)], prompt.length));
  // no loop
  assert.ok(!stuckFromStart([...prompt, ...Array.from({ length: 1500 }, (_, i) => i)], prompt.length));
  // too short for the loop check
  assert.ok(!stuckFromStart([...prompt, ...Array(500).fill(42)], prompt.length));
});
