// Volunteer worker loop, run as a Web Worker so the page stays responsive.
// Every model runs here, in the volunteer's browser; the coordinator only
// hands out units and stores results.
//
// Speaks the coordinator protocol from GlamScribeWeb.Api.WorkController:
//   GET  {coordinator}/api/v1/demand           -> what's waiting, per routed pipeline
//   POST {coordinator}/api/v1/leases           -> 200 work unit | 204 nothing to do
//        we send {pipelines: [the one we're hosting], tasks: ["route", "ocr"]}
//   POST {coordinator}/api/v1/leases/:page_id  <- the result
//   Any of them can answer 429 with Retry-After (seconds) when we're over a
//   request or lease limit: we wait that long and ask again (`polite`).
//
// A unit's `task` is either
//   "route": run the routing models (page classifier, crop script model,
//            layout) and send their raw outputs; the coordinator decides the
//            page's pipeline from them (GlamScribe.RawClassification);
//   "ocr":   read a page whose pipeline is the one we're hosting. We also
//            run layout detection (PP-DocLayoutV3 fp16, layout.js, ~1.3 s on WASM)
//            and send its regions with the text, like the CLI worker does for
//            whole-page models.
//
// We only load an OCR model when pages are waiting for it. The volunteer
// says which models they're willing to run (`models`); before each lease we
// check demand and host whichever of those has the most waiting pages,
// switching when demand moves. With nothing to read, we just sort pages,
// which costs a 10 MB download instead of ~1 GB.
//
// The page sends one message to start:
//   {coordinator, token, models: [model id, ...], device, maxSide, once, layout,
//    institutions: [domain, ...]}
// `institutions` (e.g. ["princeton.edu"]) limits demand and leases to those
// institutions' items; empty or absent means any, in queue order.
// and we report back with
//   {type: "log" | "hosting" | "result" | "routed" | "done" | "error", ...}.
import { loadOcr, TEXT_LABELS, RUNTIME, MODELS } from "./ocr.js";
import { fetchImage, fitSide } from "./iiif_image.js";
import { denseTiles } from "./tiles.js";

const say = (msg) => postMessage({ type: "log", msg });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Image hosts this worker can't reach for now (a library throttling us, or
// down): each failure keeps us away from the host longer (5, 10, 20, 40, then
// 60 minutes); a page read from it clears it. The lease asks for pages from
// other hosts meanwhile (`avoid_hosts`), instead of the page we gave up on.
export function hostBackoff(now = Date.now) {
  const hosts = new Map(); // host -> {failures, until}
  const host = (url) => { try { return new URL(url).host; } catch { return null; } };
  return {
    failed(url) {
      const h = host(url);
      if (!h) return 0;
      const failures = (hosts.get(h)?.failures || 0) + 1;
      const minutes = Math.min(60, 5 * 2 ** (failures - 1));
      hosts.set(h, { failures, until: now() + minutes * 60_000 });
      return minutes;
    },
    ok(url) { hosts.delete(host(url)); },
    avoid: () => [...hosts].filter(([, v]) => v.until > now()).map(([h]) => h).slice(0, 32),
  };
}

// A page whose image can't be fetched (the library down, throttling us, or
// serving a placeholder) is skipped, not the end of the run: its lease runs
// out and the queue offers it again later, and we keep away from its host
// for a while (`hosts`, a hostBackoff). null when skipped.
// (`get` and `pause` are for tests)
export async function pageImage(service, side, pageId, hosts = null, get = fetchImage, pause = sleep) {
  try {
    const got = await get(service, side);
    hosts?.ok(service);
    return got;
  } catch (e) {
    const minutes = hosts?.failed(service);
    say(`Skipped a page whose picture couldn't be loaded: ${e?.message || e}` +
        (minutes ? `; reading other institutions' pages for ${minutes} ${minutes === 1 ? "minute" : "minutes"}` : ""));
    await pause(5_000);
    return null;
  }
}

// The coordinator rate-limits workers (429 + Retry-After, in seconds): wait
// as asked and try again, a few times, then hand the 429 to the caller.
async function polite(request, tries = 5) {
  for (let i = 0; ; i++) {
    const res = await request();
    if (res.status !== 429 || i >= tries) return res;
    const secs = parseInt(res.headers.get("retry-after"), 10) || 60;
    say(`The server asked us to slow down; waiting ${secs} seconds`);
    await sleep(secs * 1000);
  }
}

// A model's loading progress for the status line (and a terminal
// volunteer's log): transformers.js reports the total across the model's
// files ("progress_total", sizes looked up first, so the total holds still);
// say it every few seconds, not every chunk. "loading", not "downloading":
// a cached model reports too, just faster.
export function loadProgress(label, report = say, now = Date.now, every = 3000) {
  let last = now();
  return (e) => {
    if (e?.status !== "progress_total" || !(e.total > 0) || e.loaded >= e.total) return;
    if (now() - last < every) return;
    last = now();
    const mb = (b) => Math.round(b / 1e6);
    report(`Loading ${label}: ${Math.floor(e.progress)}% (${mb(e.loaded)} of ${mb(e.total)} MB)`);
  };
}

// Why the coordinator refused a result, in one line: its `error` and the
// first few field problems (`details`, nested as GlamScribe.Volunteer.Submission
// reports them: "regions.3.bbox is outside the page").
export function refusal(body) {
  const flat = (d, path) =>
    Array.isArray(d) && d.every((m) => typeof m === "string")
      ? d.map((m) => `${path.join(".")} ${m}`)
      : d && typeof d === "object"
      ? Object.entries(d).flatMap(([k, v]) => flat(v, [...path, k]))
      : [];
  return [body?.error || "no reason given", ...flat(body?.details, []).slice(0, 3)].join("; ");
}

// Trying again can't help (the coordinator refused the token): the run stops.
export class Fatal extends Error {}

// How long to wait before starting over after an unexpected failure: 15 s,
// doubling while nothing succeeds, at most 5 minutes.
export const backoffMs = (failures) => Math.min(300_000, 15_000 * 2 ** Math.max(0, failures - 1));

// The site's version of this code (x-worker-version on its API answers,
// GlamScribeWeb.WorkerVersion): the first one a worker sees is the one it
// was loaded with. When the site reports another (it was deployed with new
// worker code), the worker finishes the page in hand and restarts, which
// loads the new code; a tab left open for days keeps up with the site.
export function codeVersion() {
  let first = null, latest = null;
  return {
    seen(res) {
      const v = res?.headers?.get?.("x-worker-version");
      if (v) { first ??= v; latest = v; }
      return res;
    },
    changed: () => first !== null && latest !== first,
  };
}

// A volunteer's tab should keep working unattended: anything unexpected
// (the coordinator restarting for a deploy, a dropped connection, a model
// download failing) ends this worker, and after a pause the page starts a
// fresh one (`restart`, as after a GPU failure), so nothing broken carries
// over. Only a Fatal error stops the run.
export async function supervise(cfg, go = run, pause = sleep) {
  const state = { progressed: false };
  try {
    await go(cfg, state);
  } catch (e) {
    if (e instanceof Fatal) {
      postMessage({ type: "error", msg: e.message });
      return;
    }
    const failures = state.progressed ? 1 : (cfg.failures || 0) + 1;
    const wait = backoffMs(failures);
    say(`Something went wrong (${e?.message || e}); starting again in ${Math.round(wait / 1000)} seconds`);
    await pause(wait);
    postMessage({ type: "restart", cfg: { ...cfg, resume: null, failures } });
  }
}

onmessage = ({ data: cfg }) => supervise(cfg);

// The page models (router, script, layout) come from the Hub, pinned to the
// commit in native/llama/weights.json ("revision"), whose SHA-256s the command-line
// volunteers check; a pinned commit's files can't change under us.
export const PAGE_MODELS =
  "https://huggingface.co/tpendragon/ocr-runner-page-models/resolve/55d61e5eab93524e281d06a73d430ced20252ce2/";

// The router is small (10 MB) and only loaded the first time we get a route task.
let router;
async function getRouter() {
  if (!router) {
    router = await import("./router.js");
    await router.loadRouter("wasm", PAGE_MODELS);
  }
  return router;
}

// The crop script model (5 MB) reads the page at 1600 px, which the 512 px page
// classifier can't. Optional: if it can't load, the page classifier's outputs
// are sent alone.
let script;
async function getScript() {
  if (script === undefined) {
    try {
      script = await import("./script.js");
      await script.loadScript("wasm", PAGE_MODELS);
    } catch (e) {
      say(`Couldn't load the script model (${e.message || e}); sorting with the page classifier alone`);
      script = null;
    }
  }
  return script;
}

// The layout model (fp16, 68 MB; as accurate as the 134 MB fp32 file) is
// loaded the first time we read a page.
// It runs in its own thread (layout_worker.js), so that the next page's
// layout can run while this page is read.
let layout;
async function getLayout() {
  if (!layout) {
    const url = PAGE_MODELS + "pp_doclayout_v3_fp16.onnx";
    if (typeof Worker === "undefined") {
      layout = await import("./layout.js");
      await layout.loadLayout("wasm", url);
    } else {
      const client = layoutClient(new Worker(new URL("./layout_worker.js", import.meta.url), { type: "module" }));
      await client.load(url);
      layout = client;
    }
  }
  return layout;
}

// layout_worker.js's side of the conversation: `detect(bitmap)` sends a copy
// of the bitmap (the caller keeps its own) and resolves with the regions.
export function layoutClient(worker, copy = (b) => createImageBitmap(b)) {
  let next = 0;
  const waiting = new Map();
  worker.onmessage = ({ data: { id, result, error } }) => {
    const w = waiting.get(id);
    waiting.delete(id);
    if (error) w.reject(new Error(error));
    else w.resolve(result);
  };
  // the thread itself failing (its script didn't load): every request fails
  worker.onerror = (e) => {
    for (const w of waiting.values()) w.reject(new Error(`layout worker: ${e?.message || "failed"}`));
    waiting.clear();
  };
  const ask = (msg, transfer = []) => new Promise((resolve, reject) => {
    const id = ++next;
    waiting.set(id, { resolve, reject });
    worker.postMessage({ id, ...msg }, transfer);
  });
  return {
    load: (url) => ask({ url }),
    detect: async (img) => {
      const bitmap = await copy(img);
      return ask({ bitmap }, [bitmap]);
    },
  };
}

// How far to turn a page clockwise to make it upright: the route's `rotate`
// is how far it is off (0, 90, 180, 270), as in PageProcessor.process_route/3.
export const uprightTurn = (unit) => (360 - (unit.route?.rotate || 0)) % 360;

// A box found on an image turned `fix` degrees clockwise, back in the
// unturned image's pixels (w x h): GlamScribe.Regions.unrotate/4.
export function unrotateBox([u1, v1, u2, v2], fix, w, h) {
  switch (fix) {
    case 90: return [v1, h - u2, v2, h - u1];
    case 180: return [w - u2, h - v2, w - u1, h - v1];
    case 270: return [w - v2, u1, w - v1, u2];
    default: return [u1, v1, u2, v2];
  }
}

// A layout box (on the upright image) in the page's full-size pixels: undo
// the turn, then scale from the fetched image (w x h) to the page.
export function toPage(bbox, fix, w, h, unit) {
  const sx = (unit.width || w) / w, sy = (unit.height || h) / h;
  const [x1, y1, x2, y2] = unrotateBox(bbox, fix, w, h);
  return [x1 * sx, y1 * sy, x2 * sx, y2 * sy].map(Math.round);
}

function turn(bitmap, fix) {
  if (!fix) return bitmap;
  const quarter = fix === 90 || fix === 270;
  const cw = quarter ? bitmap.height : bitmap.width, ch = quarter ? bitmap.width : bitmap.height;
  const canvas = new OffscreenCanvas(cw, ch);
  const ctx = canvas.getContext("2d");
  ctx.translate(cw / 2, ch / 2);
  ctx.rotate((fix * Math.PI) / 180);
  ctx.drawImage(bitmap, -bitmap.width / 2, -bitmap.height / 2);
  return canvas.transferToImageBitmap();
}

// Layout regions for a page, in the page's full-size coordinates, shaped like
// PageProcessor's output for whole-page models: a "page" region that carries
// the text's model, then the layout regions (no text of their own). Layout
// runs on the page turned upright; the boxes come back in the page's own
// pixels (the IIIF canvas). Returns {regions, layout} or null.
// `l`: layout's result on the page turned upright (prepare's `layout`).
export function pageRegions(l, { fix, bitmap }, unit, pipeline) {
  if (!l.regions.length) return null;
  const regions = layoutRegions(l.regions, fix, bitmap.width, bitmap.height, unit, pipeline);
  return { regions, layout: l };
}

// `pageRegions`' mapping: the page region, then each layout region
export function layoutRegions(regions, fix, w, h, unit, pipeline) {
  return [
    { order: -1, label: "page", bbox: toPage([0, 0, w, h], 0, w, h, unit), score: 1, text: null, model: pipeline, tier: 1 },
    ...regions.map((r) => ({ ...r, text: null, model: pipeline, tier: 1, bbox: toPage(r.bbox, fix, w, h, unit) })),
  ];
}

// Region-mode results (each layout region read separately on the upright
// image, with its text) in the page's full-size coordinates, like
// PageProcessor's region tiers. `w` x `h`: the fetched image, unturned.
export function regionsInPageCoords(regions, fix, w, h, unit, pipeline) {
  return regions.map(({ ms, new_tokens, ...r }) => ({
    ...r, model: r.text == null ? null : pipeline, tier: 1, bbox: toPage(r.bbox, fix, w, h, unit),
  }));
}

// Of the models the volunteer allows, the one whose pipeline has the most
// pages waiting (null if none are wanted).
export function choose(models, demand) {
  let best = null, bestWaiting = 0;
  for (const id of models) {
    const row = (demand.pipelines || []).find((p) => p.pipeline === MODELS[id]?.pipeline);
    if (row && row.waiting > bestWaiting) { best = id; bestWaiting = row.waiting; }
  }
  return best;
}

// Let a loaded model go, returning null for the variable that held it. Its
// sessions' WebGPU buffers aren't freed by garbage collection: a worker that
// dropped the model whenever its queue emptied and loaded it again when pages
// came back grew the browser's GPU process by ~750 MB a time, until the
// machine ran out. A model that won't let go cleanly is no reason to stop.
export async function letGo(ocr) {
  try {
    await ocr?.dispose?.();
  } catch (e) {
    say(`Couldn't release the old model (${e?.message || e})`);
  }
  return null;
}

// A dense page's tiles (tiles.js): cut from the page fetched at most this
// long, about 3 tiles of ~1540 px a side, each read with up to this many
// tokens (unless the route says).
export const TILE_FETCH_SIDE = 4608;
export const TILE_TOKENS = 4096;

// ORT WebGPU buffer allocation/mapping failures and wasm heap overruns: the
// runtime's memory, not the page, so a fresh worker can usually read it.
export function gpuFailure(e) {
  return /Failed to (download data from buffer|allocate memory)|MapAsync|memory access out of bounds/i
    .test(String(e?.stack || e?.message || e));
}

async function run(cfg, state = {}) {
  const { coordinator, token, model, device = "webgpu", maxSide = 1024, once = false,
          layout: withLayout = true, institutions = [] } = cfg;
  let { models, resume } = cfg;
  models = (models || (model ? [model] : [])).filter((id) => MODELS[id]);
  // the volunteer's institution preference (empty: any)
  const prefer = (institutions || []).filter((d) => typeof d === "string" && d);
  const demandQuery = prefer.length ? "?institutions=" + encodeURIComponent(prefer.join(",")) : "";
  const preferBody = prefer.length ? { institutions: prefer } : {};
  const headers = { Authorization: `Bearer ${token}`, "Content-Type": "application/json" };
  const version = codeVersion();
  const hosts = hostBackoff();
  const post = (path, body = {}) =>
    polite(() => fetch(coordinator + path, { method: "POST", headers, body: JSON.stringify(body) }))
      .then(version.seen);

  let hosting = null; // model id we're hosting, if any
  let ocr = null;     // its loaded pipeline (lazy)

  const leaseBody = () => ({
    pipelines: hosting ? [MODELS[hosting].pipeline] : [], tasks: ["route", "ocr"], ...preferBody,
    ...(hosts.avoid().length ? { avoid_hosts: hosts.avoid() } : {}),
  });

  // What reading `unit` takes before the model: how to read it, its image,
  // and its layout (started in layout_worker.js, awaited when it's read).
  // null: no image to be had (pageImage skipped it).
  const prepare = async (unit) => {
    // how to read it: the route's `read` (PageRouter.read_options/2) wins
    // over the page's defaults
    const read = { max_side: maxSide, mode: "page", ...(unit.route?.read || {}) };
    // (a runner without region reading, like Nemotron's, reads the whole page)
    const regionMode = read.mode === "regions" && withLayout && !!ocr.recognizeRegions;
    // a page too dense for one reading (one ran out of tokens): read in tiles
    const tileMode = read.mode === "tiles" && !!ocr.recognizeRegions;
    // a whole-page reading (no layout, or no text regions)
    // uses the route's page size, which can differ from the crop size
    const pageSide = read.page_max_side ?? read.max_side;
    // region crops come from a larger image (each crop up to max_side), tiles
    // from one about 3 tiles a side, so each tile is read near its own size
    // (and a page read larger than 1600 px, e.g. Nemotron's 2048, needs a larger image)
    const fetchSide = tileMode ? TILE_FETCH_SIDE : regionMode ? 2400 : Math.max(1600, pageSide);
    // (fetchImage also copes with level 0 servers' fixed sizes and tiles)
    const fetched = await pageImage(unit.image_service, fitSide(fetchSide, unit.width, unit.height), unit.page_id, hosts);
    if (!fetched) return null;
    const prep = { read, regionMode, tileMode, pageSide, fetched, fix: uprightTurn(unit),
                   bitmap: null, up: null, layout: null, tiles: null };
    if (withLayout || tileMode) {
      // layout and tiles are on the page turned upright
      prep.bitmap = await createImageBitmap(fetched.blob);
      prep.up = turn(prep.bitmap, prep.fix);
    }
    if (withLayout) {
      prep.layout = getLayout().then((l) => l.detect(prep.up));
      prep.layout.catch(() => {}); // (its failure is dealt with when the page is read)
    }
    if (tileMode) {
      // by its layout, in order, a region too big to read at once in tiles
      // (or the page in tiles, with no layout)
      prep.tiles = (prep.layout ? prep.layout.catch(() => null) : Promise.resolve(null))
        .then((l) => denseTiles(prep.up, l?.regions, read.max_side, (r) => TEXT_LABELS.has(r.label)));
      prep.tiles.catch(() => {});
    }
    return prep;
  };

  const askDemand = async () =>
    (await version.seen(await polite(() => fetch(coordinator + "/api/v1/demand" + demandQuery, { headers })))).json();

  // The next page, leased and prepared while this one is read (a browser may
  // hold 2 leases), so the model goes from one page to the next without
  // waiting on the lease, the image server or layout: a promise of
  // {unit, prep} (prep undefined: prepare it then), or null. Not when the
  // loop's own checks would change course: newer worker code to load, or
  // another model now wanted more than ours.
  let ahead = null;
  const leaseAhead = async () => {
    let unit;
    try {
      if (version.changed() || choose(models, await askDemand()) !== hosting || version.changed()) return null;
      const res = await post("/api/v1/leases", leaseBody());
      if (res.status !== 200) return null;
      unit = await res.json();
      return { unit, prep: unit.task === "ocr" ? await prepare(unit) : undefined };
    } catch {
      return unit ? { unit, prep: undefined } : null;
    }
  };

  while (true) {
    // a page this worker's predecessor failed to read on the GPU (see below):
    // read it again with the lease it already holds, before anything else
    const resumed = resume;
    resume = null;
    // the page leased during the last read: read it with the model we host
    const early = !resumed && ahead ? await ahead : null;
    ahead = null;
    // the site has newer worker code: restart to load it (between pages)
    if (!resumed && !early && version.changed()) {
      say("The site's volunteer code was updated; restarting to load it");
      postMessage({ type: "restart", cfg: { ...cfg, resume: null, failures: 0 } });
      return;
    }
    // 1. what's needed? host the allowed model with the most waiting pages
    const demand = resumed || early ? null : await askDemand();
    const want = resumed ? resumed.hosting : early ? hosting : choose(models, demand);
    if (want !== hosting) {
      hosting = want;
      // let the old model go (its GPU memory too); the next OCR task loads the new one
      ocr = await letGo(ocr);
      postMessage({ type: "hosting", model: hosting });
      say(hosting ? `Pages are waiting for ${MODELS[hosting].label}; loading it`
                  : "No pages need the models you chose; sorting pages instead");
    }

    // 2. lease: reading work for what we host, else a page to sort
    let unit = resumed?.unit || early?.unit;
    if (!unit) {
      const lease = await post("/api/v1/leases", leaseBody());
      if (lease.status === 204) {
        if (once) break;
        say("Nothing to do right now; checking again in 30 seconds");
        await sleep(30_000);
        continue;
      }
      if (lease.status === 429) continue; // still limited after waiting: start over
      if (lease.status === 401 || lease.status === 403) {
        throw new Fatal(`GlamScribe no longer accepts this browser's token. Reload the page to join again with a new name (HTTP ${lease.status})`);
      }
      if (!lease.ok) throw new Error(`couldn't get a page from the server (error ${lease.status})`);
      unit = await lease.json();
    }

    if (unit.task === "route") {
      // 3a. pick the model for the page: the router wants a 512 px image
      say("Sorting a page…");
      const small = await pageImage(unit.image_service, fitSide(512, unit.width, unit.height), unit.page_id, hosts);
      if (!small) continue;
      const img = await createImageBitmap(small.blob);
      // send what the models produced; the coordinator makes every decision
      // (GlamScribe.RawClassification): the page classifier's heads, and on
      // the 1600 px image the script model's windows and the layout regions
      const raw = { v: 1, page: (await (await getRouter()).classify(img)).heads };
      const sm = await getScript();
      // without the 1600 px image the page classifier's heads go alone
      // (the coordinator takes scripts from the catalog and those heads)
      const large = await pageImage(unit.image_service, fitSide(1600, unit.width, unit.height), unit.page_id, hosts);
      const big = large && await createImageBitmap(large.blob);
      if (sm && big) {
        const s = await sm.classify(big);
        raw.script = { script: s.script, orientation: s.orientation };
      }
      if (withLayout && big) {
        try {
          const l = await (await getLayout()).detect(big);
          raw.layout = { width: l.width, height: l.height,
                         regions: l.regions.map(({ bbox, label, score }) => ({ bbox, label, score })) };
        } catch (e) {
          say(`Couldn't find the page's blocks (${e?.message || e}); sorting without the table check`);
        }
      }
      const res = await post(`/api/v1/leases/${unit.page_id}`, { task: "route", raw });
      const body = await res.json().catch(() => ({}));
      state.progressed = true;
      postMessage({ type: "routed", page_id: unit.page_id, status: res.status, body });
      continue;
    }

    // 3b. read it with the model we're hosting
    if (!ocr) {
      const dtype = MODELS[hosting].dtype[device];
      say(`Loading ${MODELS[hosting].label} (the first time, this downloads it)…`);
      const runner = MODELS[hosting].runner;
      ocr = runner === "nemotron"
        ? await (await import("./nemotron.js")).loadNemotron({ device, dtype, localOnly: false })
        : runner === "kraken"
        ? await (await import("./kraken.js")).loadKraken({ device, localOnly: false })
        // the coordinator's copy if it serves one, else the Hugging Face CDN
        : await loadOcr({ model: hosting, device, dtype, localOnly: false,
            progress: loadProgress(MODELS[hosting].label.split(" (")[0]) });
      say(`Model ready in ${(ocr.load_ms / 1000).toFixed(1)} seconds`);
    }
    const prep = early?.unit === unit && early.prep !== undefined ? early.prep : await prepare(unit);
    if (!prep) continue;
    const { read, regionMode, tileMode, pageSide, fix, bitmap, up } = prep;
    const { blob: image, url: imageUrl } = prep.fetched;
    const tiles = tileMode ? await prep.tiles : null;
    say(`Reading a page (${tileMode ? `a dense page, in ${tiles.length} parts` : regionMode ? "block by block" : "the whole page"})…`);

    let r, seg = null;
    if (tileMode) {
      // each tile read at its own size, with the route's token budget
      ahead = leaseAhead();
      r = await ocr.recognizeRegions(up, tiles, { cropMax: read.max_side, cropPixels: Infinity, pageMax: pageSide,
        maxNewTokens: read.max_new_tokens ?? TILE_TOKENS, readAll: true });
      r.image_size = [up.width, up.height];
      const l = prep.layout && await prep.layout.catch(() => null);
      seg = { regions: regionsInPageCoords(r.regions, fix, bitmap.width, bitmap.height, unit, MODELS[hosting].pipeline),
              layout: l };
      say(`Read a page in ${(r.elapsed_ms / 1000).toFixed(1)} seconds (${tiles.length} parts)`);
    } else if (regionMode) {
      // the crops come from its layout, on the page turned upright
      const l = await prep.layout;
      ahead = leaseAhead();
      r = await ocr.recognizeRegions(up, l.regions, { cropMax: read.max_side, pageMax: pageSide });
      r.image_size = [up.width, up.height];
      seg = { regions: regionsInPageCoords(r.regions, fix, bitmap.width, bitmap.height, unit, MODELS[hosting].pipeline),
              layout: l };
      say(`Read a page in ${(r.elapsed_ms / 1000).toFixed(1)} seconds (${l.regions.length} blocks)`);
    } else {
      const attempt = resumed?.attempt || 0;
      const fallback = MODELS[hosting].fallbackPixels;
      if (attempt > 0 && fallback && read.max_pixels > fallback) read.max_pixels = fallback;
      ahead = leaseAhead();
      try {
        r = await ocr.recognize(image, { maxSide: pageSide, maxPixels: read.max_pixels, rotate: unit.route?.rotate || 0,
          // Kraken reads lines right to left on Hebrew and Arabic pages
          rtl: ["hebrew", "arabic", "syriac"].some((s) => (unit.route?.scripts || []).includes(s)),
          ...(read.max_new_tokens ? { maxNewTokens: read.max_new_tokens } : {}),
          // the route can turn the model's DRY repetition penalty off (tables,
          // whose rows repeat legitimately)
          ...(read.dry === false ? { dry: false } : {}),
          // the route can ask for another prompt (LightOnOCR-3's "grounding",
          // which boxes each block)
          ...(read.prompt ? { prompt: read.prompt } : {}) });
      } catch (e) {
        if (!gpuFailure(e)) throw e;
        // WebGPU now and then can't allocate or map a buffer on a big page
        // (about 1 read in 10 for Chandra at 2.6 MP), and a wasm heap overrun
        // poisons the whole ONNX Runtime instance: a model reloaded in this
        // worker fails too. So hand the lease to a fresh worker (the page
        // restarts us with `resume`), which retries at the model's fallback
        // size; after that, leave the page to its lease expiry.
        const msg = String(e?.message || e).slice(0, 100);
        if (attempt >= 1) {
          say(`This page failed on the graphics card again (${msg}); leaving it for another volunteer`);
          postMessage({ type: "restart", cfg: { ...cfg, resume: null } });
        } else {
          say(`This page failed on the graphics card (${msg}); restarting to try again`);
          postMessage({ type: "restart", cfg: { ...cfg, resume: { unit, hosting, attempt: attempt + 1 } } });
        }
        return;
      }
      say(`Read a page in ${(r.elapsed_ms / 1000).toFixed(1)} seconds`);

      // layout: regions for segmentation (text stays whole-page). Optional: a
      // failure here never costs the reading.
      if (prep.layout) {
        try {
          seg = pageRegions(await prep.layout, prep, unit, MODELS[hosting].pipeline);
          if (seg) say(`Found ${seg.layout.regions.length} blocks in ${(seg.layout.elapsed_ms / 1000).toFixed(1)} seconds`);
        } catch (e) {
          say(`Couldn't find the page's blocks (${e?.message || e}); sending the text without them`);
        }
      }
    }

    // a GPU computing NaN reads every page as "!", and one computing other
    // garbage repeats one token from the first ("热线"): say so (the
    // coordinator refuses the reading and offers the page to someone else)
    if (r.nan_logits || r.stuck) say("This browser's graphics card gave an unusable result for this page, so it will go to " +
      `another volunteer. Your graphics card may not run ${MODELS[hosting].label.split(" (")[0]} correctly.`);

    // 4. submit the result
    const res = await post(`/api/v1/leases/${unit.page_id}`, {
      text: r.text,
      regions: seg?.regions || [],
      pipeline: MODELS[hosting].pipeline,
      provenance: {
        // provenance is typed server-side (GlamScribe.Volunteer.Provenance): dtype is a string
        runtime: ocr.runtime || RUNTIME, model: hosting, device,
        dtype: typeof ocr.dtype === "string" ? ocr.dtype : JSON.stringify(ocr.dtype),
        elapsed_ms: Math.round(r.elapsed_ms),
        image_size: r.image_size,
        new_tokens: r.new_tokens,
        ...(r.truncated ? { truncated: true } : {}),
        read: tileMode
          ? { max_side: read.max_side, mode: "tiles", max_new_tokens: read.max_new_tokens ?? TILE_TOKENS }
          : regionMode
          ? { max_side: read.max_side, mode: "regions", whole_page: !!r.whole_page }
          : { max_side: pageSide, mode: "page", ...(read.max_pixels ? { max_pixels: read.max_pixels } : {}),
              ...(read.max_new_tokens ? { max_new_tokens: read.max_new_tokens } : {}),
              ...(read.dry === false ? { dry: false } : {}),
              ...(read.prompt ? { prompt: read.prompt } : {}) },
        route: unit.route,
        ...(seg?.layout && { layout_model: seg.layout.model, layout_ms: seg.layout.elapsed_ms,
                     layout_device: seg.layout.device }),
      },
    });
    const body = await res.json().catch(() => ({}));
    // (409: the lease lapsed or someone else settled it; nothing to explain)
    if (!res.ok && res.status !== 409) say(`The server didn't accept this page: ${refusal(body)}`);
    state.progressed = true;
    postMessage({ type: "result", page_id: unit.page_id, status: res.status, body, text: r.text, timings: r,
                  image_url: imageUrl });
  }
  postMessage({ type: "done" });
}
