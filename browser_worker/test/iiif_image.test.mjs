// node --test browser_worker/test/*.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { planImage, fetchImage, fetchRetry, sizedUrl, fitSide, ImageUnavailable } from "../iiif_image.js";

const S = "https://triclops.example.edu/iiif/2/standard/cul:x";
// Columbia's (an Image API 2, level 0 server): three fixed sizes, 512 px tiles
const columbia = {
  "@context": "http://iiif.io/api/image/2/context.json", width: 4011, height: 5915,
  sizes: [{ width: 174, height: 256 }, { width: 521, height: 768 }, { width: 868, height: 1280 }],
  tiles: [{ width: 512, scaleFactors: [1, 2, 4, 8, 16, 32] }],
  profile: ["http://iiif.io/api/image/2/level0.json"],
};

test("a listed size big enough is used as is (Image API 2 asks for w,)", () => {
  assert.deepEqual(planImage(S, columbia, 512), {
    kind: "size", width: 521, height: 768, url: `${S}/full/521,/0/default.jpg` });
  assert.equal(planImage(S, columbia, 1280).url, `${S}/full/868,/0/default.jpg`);
  // 1280 is too small for a 1600 px read: tiles at half scale (2958 px) instead
  const p = planImage(S, columbia, 1600);
  assert.equal(p.kind, "tiles");
  assert.equal(p.height, 2958);
});

test("bigger than any listed size: tiles at the nearest scale, with exact edge tiles", () => {
  const p = planImage(S, columbia, 2400);
  // 5915 / 2 = 2958 ≥ 2400·0.95, and 4 would be too small
  assert.equal(p.kind, "tiles");
  assert.deepEqual([p.width, p.height], [2006, 2958]);
  assert.equal(p.tiles.length, 4 * 6);
  assert.deepEqual(p.tiles[0], { x: 0, y: 0, w: 512, h: 512, url: `${S}/0,0,1024,1024/512,/0/default.jpg` });
  // the last column and row are cut to the image (the URLs Columbia answered)
  const last = p.tiles[p.tiles.length - 1];
  assert.deepEqual(last, { x: 1536, y: 2560, w: 470, h: 398,
    url: `${S}/3072,5120,939,795/470,/0/default.jpg` });
  assert.equal(p.preview, `${S}/full/868,/0/default.jpg`);
});

test("Image API 3 asks for w,h; with no sizes or tiles, the whole image (max)", () => {
  const v3 = { "@context": "http://iiif.io/api/image/3/context.json", width: 1000, height: 2000 };
  assert.equal(planImage(S, { ...v3, sizes: [{ width: 500, height: 1000 }] }, 900).url,
    `${S}/full/500,1000/0/default.jpg`);
  assert.equal(planImage(S, v3, 900).url, `${S}/full/max/0/default.jpg`);
  assert.equal(planImage(S, { ...columbia, sizes: [], tiles: [] }, 900).url, `${S}/full/full/0/default.jpg`);
  // tiles with no tile height, a tile budget, and too-small sizes fall back to the largest
  const many = { ...v3, width: 40000, height: 40000, tiles: [{ width: 256, scaleFactors: [1, 2, 4, 64] }] };
  assert.ok(planImage(S, many, 40000).tiles.length <= 120);
  assert.equal(planImage(S, { ...v3, sizes: [{ width: 10, height: 20 }] }, 900).url,
    `${S}/full/10,20/0/default.jpg`);
  assert.equal(planImage(S, { width: 0 }, 900), null);
});

// a fetch that answers from a table: url -> status (200 bodies are the url)
const fakeFetch = (table, seen = []) => async (url) => {
  seen.push(url);
  const status = typeof table[url] === "number" ? table[url] : table[url] ? 200 : 404;
  return { ok: status === 200, status,
    blob: async () => `blob:${url}`, json: async () => table[url] };
};

test("servers that make any size cost one request", async () => {
  const seen = [];
  const r = await fetchImage(S, 1600, { fetch: fakeFetch({ [sizedUrl(S, 1600)]: 200 }, seen) });
  assert.deepEqual(r, { blob: `blob:${sizedUrl(S, 1600)}`, url: sizedUrl(S, 1600) });
  assert.deepEqual(seen, [sizedUrl(S, 1600)]);
});

test("a level 0 server: info.json, then a listed size or stitched tiles", async () => {
  const table = { [`${S}/info.json`]: columbia, [`${S}/full/868,/0/default.jpg`]: 200 };
  const r = await fetchImage(S, 1280, { fetch: fakeFetch(table) });
  assert.equal(r.url, `${S}/full/868,/0/default.jpg`);

  let stitched;
  const r2 = await fetchImage(S, 2400, {
    fetch: fakeFetch(table),
    stitch: async (plan, side, get) => { stitched = [plan.tiles.length, side, await get(plan.preview)]; return "joined"; },
  });
  assert.deepEqual(r2, { blob: "joined", url: `${S}/full/868,/0/default.jpg` });
  assert.deepEqual(stitched, [24, 2400, `blob:${S}/full/868,/0/default.jpg`]);
});

test("other failures are the page's error, not a reason to look further", async () => {
  await assert.rejects(fetchImage(S, 512, { fetch: fakeFetch({ [sizedUrl(S, 512)]: 503 }) }), /HTTP 503/);
  // refused and no info.json
  await assert.rejects(fetchImage(S, 512, { fetch: fakeFetch({}) }), /no info.json/);
  // an info.json without dimensions
  await assert.rejects(fetchImage(S, 512, { fetch: fakeFetch({ [`${S}/info.json`]: { width: 0 } }) }), /offers no size/);
  // a listed size that then fails
  await assert.rejects(fetchImage(S, 512, { fetch: fakeFetch({ [`${S}/info.json`]: columbia, [`${S}/full/521,/0/default.jpg`]: 500 }) }),
    /HTTP 500/);
});

const noWait = async () => {};

test("a request that fails outright is tried again, then named with its library", async () => {
  let n = 0;
  const flaky = async (url) => {
    if (++n < 3) throw new TypeError("Failed to fetch");
    return { ok: true, status: 200, url, blob: async () => "img" };
  };
  const r = await fetchImage(S, 1600, { fetch: flaky, wait: noWait });
  assert.equal(r.blob, "img");
  assert.equal(n, 3);

  const waits = [];
  const down = async () => { throw new TypeError("Failed to fetch"); };
  await assert.rejects(fetchRetry(down, sizedUrl(S, 1600), { wait: async (ms) => waits.push(ms) }), (e) =>
    e instanceof ImageUnavailable && /couldn't reach triclops\.example\.edu \(Failed to fetch\) after 3 tries/.test(e.message));
  assert.deepEqual(waits, [2000, 4000]);
});

test("a redirect to a library's placeholder image is no image, not a page to read", async () => {
  const placeholder = async (url) => ({ ok: true, status: 200, blob: async () => "grey",
    url: "https://triclops.example.edu/iiif/2/standard/placeholder:unavailable/full/!1600,1600/0/default.jpg" });
  await assert.rejects(fetchImage(S, 1600, { fetch: placeholder, wait: noWait }),
    (e) => e instanceof ImageUnavailable && /served a placeholder/.test(e.message));
  // HTTP errors are answers: not retried
  let n = 0;
  const gone = async (url) => { n++; return { ok: false, status: 503, url }; };
  await assert.rejects(fetchImage(S, 512, { fetch: gone, wait: noWait }), /HTTP 503/);
  assert.equal(n, 1);
});

test("fitSide never asks for more than the image (TAMU refuses to upscale)", () => {
  assert.equal(fitSide(1600, 261, 868), 868);
  assert.equal(fitSide(1600, 3000, 4000), 1600);
  assert.equal(fitSide(1600, undefined, undefined), 1600);
  assert.equal(fitSide(2400, 0, 0), 2400);
});
