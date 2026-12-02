// node --test browser_worker/test/*.test.mjs   (ocr.js's pure helpers; no browser)
import { test } from "node:test";
import assert from "node:assert/strict";
const { dryPenalties, DRY_DEFAULTS } = await import("../ocr.js");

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
