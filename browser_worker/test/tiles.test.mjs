// node --test browser_worker/test/*.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { inkOf, cutCost, cuts, tileGrid, denseRegions, denseTiles, outermost } from "../tiles.js";

// A synthetic page mask: `w` x `h`, ink where `ink(x, y)`.
function page(w, h, ink) {
  const mask = new Uint8Array(w * h);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) mask[y * w + x] = ink(x, y) ? 1 : 0;
  return { mask, w, h };
}

// Lines of "words" (runs of ink 2 px apart within a word, 6 px between
// words) on rows y % 10 < 6, in two columns split by a ruled line at x = 100
// with a 10 px gutter either side.
const twoColumns = page(200, 120, (x, y) =>
  x === 100 || (y % 10 < 6 && Math.abs(x - 100) > 10 && x % 12 < 8 && x % 2 === 0));

test("ink is what's darker than most of the page, whatever the paper's tint", () => {
  // beige paper (200, 180, 150) with one dark brown pixel
  const rgba = new Uint8Array(4 * 4);
  for (let i = 0; i < 4; i++) rgba.set([200, 180, 150, 255], 4 * i);
  rgba.set([60, 40, 30, 255], 4 * 2);
  assert.deepEqual([...inkOf(rgba, 4, 1).mask], [0, 0, 1, 0]);
});

test("a vertical cut costs the rows whose words it splits, less any ruled line on it", () => {
  const cost = cutCost(twoColumns, "x", 30, 3);
  // through words: about every inked row of the column's text
  assert.ok(cost[50] > 40, `cost in text ${cost[50]}`);
  // on the rule, in its gutter: no word split, and the rule makes it cheaper still
  assert.ok(cost[100] < 0, `cost on the rule ${cost[100]}`);
  assert.equal(Math.min(...cost.slice(40, 160)), cost[100]);
});

test("a horizontal cut between lines splits nothing; through a line, the words on it", () => {
  const lines = page(100, 60, (x, y) => y % 10 < 6 && x % 3 < 2);
  const cost = cutCost(lines, "y", 50, 2);
  assert.equal(cost[8], 0);
  // (the cut at 6 falls between row 5, inked, and row 6, blank)
  assert.equal(cost[6], 0);
  assert.ok(cost[3] > 50);
});

test("cuts land at the cheapest place near each even split, the nearest of equals", () => {
  const cost = Float64Array.from({ length: 100 }, (_, i) => (i === 45 || i === 55 ? 0 : 5));
  // one cut near 50: 45 and 55 cost the same and are as near; the first found stays
  assert.deepEqual(cuts(cost, 2), [45]);
  // nothing cheaper in reach: the even split
  assert.deepEqual(cuts(new Float64Array(90).fill(1), 3), [30, 60]);
  // out of reach (more than a fifth of a span away) doesn't count
  const far = Float64Array.from({ length: 100 }, (_, i) => (i === 10 ? -9 : 1));
  assert.deepEqual(cuts(far, 2), [50]);
});

test("a page's tiles: cut at its gutter, then each column in bands, read down each column", () => {
  // mask at half the image's size
  const tiles = tileGrid({ ...twoColumns, scale: 2 }, 400, 240, 210);
  assert.equal(tiles.length, 4);
  assert.deepEqual(tiles.map((t) => t.order), [0, 1, 2, 3]);
  // the column cut is the rule (x = 100 in the mask, 200 in the image)
  assert.equal(tiles[0].bbox[2], 200);
  assert.equal(tiles[2].bbox[0], 200);
  // column 0's two bands, then column 1's
  assert.deepEqual([tiles[0].bbox[0], tiles[1].bbox[0], tiles[2].bbox[0]], [0, 0, 200]);
  // bands meet between lines: no line of text (rows y % 10 < 6 in the
  // mask) on both sides of the edge
  const edge = tiles[0].bbox[3] / 2;
  assert.ok(!((edge - 1) % 10 < 6 && edge % 10 < 6), `band edge at mask row ${edge} splits a line`);
  assert.equal(tiles.at(-1).bbox[3], 240);
  assert.ok(tiles.every((t) => t.label === "tile"));
});

test("a page that fits in one tile is one tile", () => {
  assert.deepEqual(tileGrid(twoColumns, 200, 120, 1540).map((t) => t.bbox), [[0, 0, 200, 120]]);
});

test("a dense page is read by its layout: regions whole and in order, one too big in tiles in its place", async () => {
  const regions = [
    { bbox: [0, 3000, 1000, 3100], label: "footer", order: 2 },
    { bbox: [0, 0, 1000, 100], label: "title", order: 0 },
    // the catalogue's table: too big to read at once
    { bbox: [0, 200, 3600, 2900], label: "table", order: 1 },
  ];
  const tilesOf = async ([x1, y1, x2, y2]) => [
    { bbox: [x1, y1, (x1 + x2) / 2, y2] }, { bbox: [(x1 + x2) / 2, y1, x2, y2] }];
  const out = await denseRegions(regions, 1540, tilesOf);
  assert.deepEqual(out.map((r) => [r.label, r.bbox, r.order, !!r.tile]), [
    ["title", [0, 0, 1000, 100], 0, false],
    ["table", [0, 200, 1800, 2900], 1, true],
    ["table", [1800, 200, 3600, 2900], 2, true],
    ["footer", [0, 3000, 1000, 3100], 3, false],
  ]);
  // a region up to a quarter over a tile is read whole, and so is a wide line
  assert.equal((await denseRegions([{ bbox: [0, 0, 1900, 1900], label: "text", order: 0 }], 1540, tilesOf)).length, 1);
  assert.equal((await denseRegions([{ bbox: [0, 0, 3100, 180], label: "title", order: 0 }], 1540, tilesOf)).length, 1);
});

test("what to read of a dense page: the layout's outermost text regions, a heading inside the table in it", async () => {
  const regions = [{ bbox: [0, 0, 100, 50], label: "text", order: 0 },
                   { bbox: [0, 60, 100, 90], label: "image", order: 1 },
                   { bbox: [0, 100, 1000, 900], label: "table", order: 2 },
                   { bbox: [200, 300, 400, 330], label: "caption", order: 3 },
                   { bbox: [0, 950, 4, 990], label: "text", order: 4 }];
  const isText = (r) => r.label !== "image";
  assert.deepEqual((await denseTiles(null, regions, 1540, isText)).map((r) => r.label), ["text", "table"]);
  // of two regions the same, one
  const twins = [{ bbox: [0, 0, 50, 50], label: "text", order: 0 }, { bbox: [0, 0, 50, 50], label: "text", order: 1 }];
  assert.deepEqual(outermost(twins).map((r) => r.order), [0]);
});
