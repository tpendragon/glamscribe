// node --test browser_worker/test/*.test.mjs   (the worker's pure helpers; no browser)
import { test } from "node:test";
import assert from "node:assert/strict";

// worker.js is a Web Worker module: give it the globals it touches on load
const posted = [];
globalThis.postMessage = (m) => posted.push(m);
globalThis.onmessage = null;
const { unrotateBox, toPage, layoutRegions, regionsInPageCoords, uprightTurn, pageImage, supervise, backoffMs, Fatal, loadProgress, refusal, codeVersion, hostBackoff, letGo, layoutClient, pageRegions } = await import("../worker.js");

test("a refused result says why, in one line", () => {
  assert.equal(
    refusal({ error: "invalid_submission",
              details: { regions: [{}, {}, {}, { bbox: ["is outside the page"] }], text: ["can't be blank"] } }),
    "invalid_submission; regions.3.bbox is outside the page; text can't be blank");
  assert.equal(refusal({ error: "pipeline_mismatch" }), "pipeline_mismatch");
  assert.equal(refusal({}), "no reason given");
  assert.equal(refusal(undefined), "no reason given");
  const many = { error: "invalid_submission", details: { a: ["1"], b: ["2"], c: ["3"], d: ["4"] } };
  assert.equal(refusal(many), "invalid_submission; a 1; b 2; c 3");
});

test("model loading progress: the total across files, every few seconds", () => {
  const said = [];
  let t = 0;
  const p = loadProgress("LightOnOCR-3 1B", (m) => said.push(m), () => t, 3000);
  const total = (loaded) => ({ status: "progress_total", loaded, total: 730e6, progress: (100 * loaded) / 730e6 });
  t = 1000; p(total(100e6));            // too soon after starting
  t = 3500; p(total(330e6));
  t = 4000; p(total(400e6));            // too soon after the last
  p({ status: "progress", file: "a.onnx", loaded: 1, total: 2 }); // one file's: ignored
  t = 7000; p(total(730e6));            // done: "model ready" follows
  t = 9000; p({ status: "progress_total", loaded: 0, total: 0, progress: 0 });
  assert.deepEqual(said, ["Loading LightOnOCR-3 1B: 45% (330 of 730 MB)"]);
});

test("unrotateBox matches GlamScribe.Regions.unrotate/4 (its doctests)", () => {
  assert.deepEqual(unrotateBox([10, 20, 30, 60], 90, 200, 100), [20, 70, 60, 90]);
  assert.deepEqual(unrotateBox([10, 20, 30, 60], 180, 200, 100), [170, 40, 190, 80]);
  assert.deepEqual(unrotateBox([10, 20, 30, 60], 270, 200, 100), [140, 10, 180, 30]);
  assert.deepEqual(unrotateBox([10, 20, 30, 60], 0, 200, 100), [10, 20, 30, 60]);
});

test("the upright turn undoes the route's rotation", () => {
  assert.equal(uprightTurn({ route: { rotate: 90 } }), 270);
  assert.equal(uprightTurn({ route: { rotate: 180 } }), 180);
  assert.equal(uprightTurn({ route: {} }), 0);
  assert.equal(uprightTurn({}), 0);
});

test("layout boxes on the upright image land in the page's own pixels", () => {
  // as PageProcessor's test: a 2000x4000 page lying 90 off, fetched at
  // 1000x2000; turned 270 it's 2000x1000, and a box there maps back
  const unit = { width: 2000, height: 4000, route: { rotate: 90 } };
  assert.deepEqual(toPage([100, 100, 300, 200], 270, 1000, 2000, unit), [1600, 200, 1800, 600]);

  const [page, region] = layoutRegions([{ bbox: [100, 100, 300, 200], label: "text", order: 0 }],
    270, 1000, 2000, unit, "browser-kraken-ppocr");
  assert.deepEqual(page.bbox, [0, 0, 2000, 4000]);
  assert.equal(page.label, "page");
  assert.deepEqual(region.bbox, [1600, 200, 1800, 600]);
  assert.equal(region.text, null);

  const [read] = regionsInPageCoords([{ bbox: [100, 100, 300, 200], text: "x", ms: 5, new_tokens: 2 }],
    270, 1000, 2000, unit, "browser-lighton3-1b");
  assert.deepEqual(read.bbox, [1600, 200, 1800, 600]);
  assert.equal(read.model, "browser-lighton3-1b");
  assert.equal(read.ms, undefined);

  // upright pages only scale
  assert.deepEqual(toPage([100, 100, 300, 200], 0, 1000, 2000, { width: 2000, height: 4000 }), [200, 200, 600, 400]);
});

test("a page whose image can't be fetched is skipped (and said), not the end of the run", async () => {
  posted.length = 0;
  const paused = [];
  const r = await pageImage("https://iiif.example.edu/x", 1600, "p1", null,
    async () => { throw new Error("couldn't reach iiif.example.edu (Failed to fetch) after 3 tries"); },
    async (ms) => paused.push(ms));
  assert.equal(r, null);
  assert.deepEqual(paused, [5000]);
  assert.match(posted.at(-1).msg, /^Skipped a page whose picture couldn't be loaded: couldn't reach iiif\.example\.edu/);

  const ok = await pageImage("s", 512, "p2", null, async (s, side) => ({ blob: `${s}@${side}` }));
  assert.deepEqual(ok, { blob: "s@512" });
});

test("a host that fails is avoided for longer each time, until a page from it reads", async () => {
  let t = 0;
  const hosts = hostBackoff(() => t);
  const fail = async () => { throw new Error("couldn't reach it (Failed to fetch)"); };
  const pause = async () => {};
  const brown = "https://repository.library.brown.edu/iiif/image/bdr:x";
  posted.length = 0;

  assert.equal(await pageImage(brown, 1600, "p1", hosts, fail, pause), null);
  assert.match(posted.at(-1).msg, /reading other institutions' pages for 5 minutes$/);
  assert.deepEqual(hosts.avoid(), ["repository.library.brown.edu"]);

  // the backoff doubles, up to an hour
  for (const want of [10, 20, 40, 60, 60]) assert.equal(hosts.failed(brown), want);
  t += 59 * 60_000;
  assert.deepEqual(hosts.avoid(), ["repository.library.brown.edu"]);
  t += 2 * 60_000;
  assert.deepEqual(hosts.avoid(), []);

  // once its pages read again, a host starts over
  assert.ok(await pageImage(brown, 512, "p2", hosts, async () => ({ blob: "b" }), pause));
  assert.equal(hosts.failed(brown), 5);
  // (a service that isn't a URL is nobody's host)
  assert.equal(hosts.failed("not a url"), 0);
});

test("after anything unexpected the worker starts over after a pause; only a Fatal error stops it", async () => {
  const paused = [];
  const pause = async (ms) => paused.push(ms);

  // the coordinator unreachable (a deploy): a fresh worker in 15 s, then longer
  posted.length = 0;
  await supervise({ token: "t", failures: 0, resume: { x: 1 } },
    async () => { throw new TypeError("Failed to fetch"); }, pause);
  assert.match(posted[0].msg, /Something went wrong \(Failed to fetch\); starting again in 15 seconds/);
  assert.deepEqual(posted[1], { type: "restart", cfg: { token: "t", failures: 1, resume: null } });

  posted.length = 0;
  await supervise({ failures: 3 }, async () => { throw new Error("x"); }, pause);
  assert.equal(posted[1].cfg.failures, 4);
  assert.deepEqual(paused, [15_000, 120_000]);

  // a page went through before the failure: back to the shortest wait
  posted.length = 0;
  await supervise({ failures: 6 }, async (cfg, state) => { state.progressed = true; throw new Error("x"); }, pause);
  assert.equal(posted[1].cfg.failures, 1);

  // a refused token: stop, saying why
  posted.length = 0;
  await supervise({}, async () => { throw new Fatal("the coordinator refused this browser's token (HTTP 401)"); }, pause);
  assert.deepEqual(posted, [{ type: "error", msg: "the coordinator refused this browser's token (HTTP 401)" }]);

  // a run that ends normally (once: nothing to do) just ends
  posted.length = 0;
  await supervise({}, async () => {}, pause);
  assert.deepEqual(posted, []);

  assert.deepEqual([1, 2, 3, 5, 6, 10].map(backoffMs), [15_000, 30_000, 60_000, 240_000, 300_000, 300_000]);
});

test("the worker notices the site's worker code changing (to restart and load it)", () => {
  const res = (v) => ({ headers: { get: (h) => (h === "x-worker-version" ? v : null) } });
  const version = codeVersion();
  // nothing seen yet, or a site that doesn't say: no change
  const r = res(null);
  assert.equal(version.seen(r), r);
  assert.equal(version.seen(undefined), undefined);
  assert.equal(version.changed(), false);
  // the first version seen is this worker's own
  version.seen(res("aaa111"));
  version.seen(res("aaa111"));
  assert.equal(version.changed(), false);
  // the site was deployed with new worker code
  version.seen(res("bbb222"));
  assert.equal(version.changed(), true);
});

test("a model let go is disposed (its GPU memory isn't garbage collected); a failure there doesn't stop the worker", async () => {
  let disposed = 0;
  assert.equal(await letGo({ dispose: async () => { disposed += 1; } }), null);
  assert.equal(disposed, 1);
  // nothing loaded, or a runner without dispose
  assert.equal(await letGo(null), null);
  assert.equal(await letGo({}), null);
  // a dispose that throws is said, not thrown
  const said = [];
  const post = globalThis.postMessage;
  globalThis.postMessage = (m) => said.push(m);
  try {
    assert.equal(await letGo({ dispose: async () => { throw new Error("device lost"); } }), null);
  } finally {
    globalThis.postMessage = post;
  }
  assert.match(said.map((m) => m.msg).join(" "), /Couldn't release the old model \(device lost\)/);
});

// a stand-in for layout_worker.js: answers each request as `answer` says
function fakeLayoutWorker(answer) {
  const w = { sent: [], transfers: [] };
  w.postMessage = (msg, transfer) => {
    w.sent.push(msg);
    w.transfers.push(transfer);
    const reply = answer(msg);
    if (reply) queueMicrotask(() => w.onmessage({ data: { id: msg.id, ...reply } }));
  };
  return w;
}

test("layout runs in its own thread: a copy of the bitmap goes there, the regions come back", async () => {
  const w = fakeLayoutWorker((m) => (m.url ? { result: { device: "wasm" } } : { result: { regions: [m.bitmap.n] } }));
  const client = layoutClient(w, async (b) => ({ n: b.n + 100 }));
  assert.deepEqual(await client.load("https://hub/layout.onnx"), { device: "wasm" });
  // concurrent requests each get their own answer
  const [a, b] = await Promise.all([client.detect({ n: 1 }), client.detect({ n: 2 })]);
  assert.deepEqual([a.regions, b.regions], [[101], [102]]);
  // the copy is transferred, so the caller's bitmap stays usable
  assert.deepEqual(w.transfers.slice(1), [[{ n: 101 }], [{ n: 102 }]]);
  assert.equal(w.sent[0].url, "https://hub/layout.onnx");
});

test("a layout failure fails that request, and a dead layout thread fails the waiting ones", async () => {
  const w = fakeLayoutWorker((m) => (m.bitmap.n === 1 ? { error: "bad image" } : null));
  const client = layoutClient(w, async (b) => b);
  await assert.rejects(client.detect({ n: 1 }), /bad image/);
  const pending = client.detect({ n: 2 });
  await new Promise((r) => setTimeout(r));
  w.onerror({ message: "script failed to load" });
  await assert.rejects(pending, /layout worker: script failed to load/);
});

test("a page's layout regions come back in page pixels, after a page region; none: null", () => {
  const prep = { fix: 0, bitmap: { width: 1000, height: 2000 } };
  const unit = { width: 2000, height: 4000 };
  const seg = pageRegions({ regions: [{ bbox: [10, 20, 30, 40], label: "text", order: 0 }] }, prep, unit, "browser-x");
  assert.deepEqual(seg.regions.map((r) => [r.label, r.bbox]), [["page", [0, 0, 2000, 4000]], ["text", [20, 40, 60, 80]]]);
  assert.equal(pageRegions({ regions: [] }, prep, unit, "browser-x"), null);
});
