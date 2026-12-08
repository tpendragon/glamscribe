#!/usr/bin/env node
// glamscribe-volunteer: read pages with GlamScribe's browser models from a
// terminal, no tab to keep open.
//
// It runs the same worker as /contribute (the site's own
// /volunteer/worker.js, so it never drifts from what browsers run) in
// Chromium's new headless mode, which gets the real GPU (Metal on a Mac,
// Vulkan on Linux) through WebGPU. The browser profile is kept, so models
// download once. Anything unexpected (a browser crash, the browser growing
// past --max-rss-mb: RSS, or on a Mac the footprint, which counts the GPU
// process's WebGPU memory) starts a fresh browser after a pause; only the
// coordinator refusing the token stops it.
//
// /contribute shows the whole command, with the volunteer's models and
// token, to copy; by hand:
//
//   curl -fsSLo glamscribe-volunteer.mjs https://glamscribe.com/volunteer/cli.mjs
//   npm install playwright && npx playwright install chromium
//   node glamscribe-volunteer.mjs --token <token> --models lighton-1b,kraken
//
// The token can also come from GLAMSCRIBE_TOKEN_FILE or GLAMSCRIBE_TOKEN,
// for a shared machine (an argument shows in `ps` and the shell's history).

import { parseArgs } from "node:util";
import { readFileSync, mkdirSync } from "node:fs";
import { homedir, platform } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { execFileSync } from "node:child_process";

// the models /contribute offers (GlamScribeWeb.ContributeLive's @models)
export const MODELS = {
  "lighton-1b": "tpendragon/LightOnOCR-3-1B-ONNX",
  "lighton-4b": "tpendragon/LightOnOCR-3-4B-ONNX",
  chandra: "tpendragon/chandra-ocr-2-ONNX",
  nemotron: "tpendragon/Nemotron-3.5-Parse-ONNX",
  kraken: "tpendragon/kraken-ppocrv6-medium-ONNX",
};

const HELP = `usage: node glamscribe-volunteer.mjs [options]

  --token TOKEN        your volunteer token (from /contribute); or set
                       GLAMSCRIBE_TOKEN_FILE (a file holding it) or GLAMSCRIBE_TOKEN
  --models LIST        models to run, comma-separated (default: lighton-1b;
                       "none" only sorts pages): ${Object.keys(MODELS).join(", ")}
  --institutions LIST  prefer pages from these institutions' domains
  --server URL         default https://glamscribe.com
  --profile DIR        browser profile, where models are cached (default
                       GLAMSCRIBE_PROFILE, else ~/.cache/glamscribe-volunteer)
  --max-rss-mb N       restart the browser above this much memory, in MB (default
                       20000; on a Mac its footprint, GPU memory included)
  --headed             show the browser window
  --quiet              only print pages read and problems`;

export function options(argv, env = process.env) {
  const { values: v } = parseArgs({
    args: argv,
    options: {
      token: { type: "string" },
      models: { type: "string", default: "lighton-1b" },
      institutions: { type: "string", default: "" },
      server: { type: "string", default: "https://glamscribe.com" },
      profile: { type: "string" },
      "max-rss-mb": { type: "string", default: "20000" },
      headed: { type: "boolean", default: false },
      quiet: { type: "boolean", default: false },
      help: { type: "boolean", default: false },
    },
  });
  if (v.help) return { help: true };
  const list = (s) => s.split(",").map((x) => x.trim()).filter(Boolean);
  const models = list(v.models).filter((m) => m !== "none");
  const unknown = models.filter((m) => !MODELS[m]);
  if (unknown.length) throw new Error(`unknown model ${unknown.join(", ")}; pick from ${Object.keys(MODELS).join(", ")}`);
  const token = (v.token ?? (env.GLAMSCRIBE_TOKEN_FILE
    ? readFileSync(env.GLAMSCRIBE_TOKEN_FILE.replace(/^~(?=\/)/, homedir()), "utf8")
    : env.GLAMSCRIBE_TOKEN) ?? "").trim();
  if (!token) throw new Error("no token: pass --token (or set GLAMSCRIBE_TOKEN_FILE); get one at /contribute");
  const maxRss = Number(v["max-rss-mb"]);
  if (!(maxRss > 0)) throw new Error("--max-rss-mb must be a positive number");
  return {
    server: new URL(v.server).origin,
    models: models.map((m) => MODELS[m]),
    institutions: list(v.institutions),
    profile: v.profile ?? env.GLAMSCRIBE_PROFILE ?? join(homedir(), ".cache", "glamscribe-volunteer"),
    maxRssMb: maxRss,
    headed: v.headed,
    quiet: v.quiet,
    token,
  };
}

// What the hook in contribute_live.ex hands the worker.
export const workerConfig = (o) => ({
  coordinator: o.server, token: o.token, models: o.models, institutions: o.institutions,
  device: "webgpu", maxSide: 1024, once: false,
});

// Chromium's flags: WebGPU on, and on Linux through Vulkan (the default GL
// path has no WebGPU in headless).
export const chromiumArgs = (os = platform()) =>
  ["--enable-unsafe-webgpu", ...(os === "linux" ? ["--enable-features=Vulkan", "--use-angle=vulkan"] : [])];

// Same schedule as the worker's own restarts: 15 s doubling to 5 minutes.
export const backoffMs = (failures) => Math.min(300_000, 15_000 * 2 ** Math.max(0, failures - 1));

// The memory (MB) of `pid`'s descendants, from `ps` output ("pid ppid rss_kb" lines).
export function treeRssMb(psOut, pid) {
  const kids = new Map();
  const rss = new Map();
  for (const line of psOut.trim().split("\n")) {
    const [p, pp, kb] = line.trim().split(/\s+/).map(Number);
    if (!(p > 0)) continue;
    rss.set(p, kb || 0);
    kids.set(pp, [...(kids.get(pp) || []), p]);
  }
  let total = 0;
  const todo = [...(kids.get(pid) || [])];
  while (todo.length) {
    const p = todo.pop();
    total += rss.get(p) || 0;
    todo.push(...(kids.get(p) || []));
  }
  return Math.round(total / 1024);
}

// macOS's `top` memory ("pid ppid mem" lines, mem like 117G, 7859M, 12K,
// maybe with a trailing + or -) as `ps` lines for treeRssMb. Its MEM is each
// process's footprint, which counts the GPU process's WebGPU buffers; RSS
// doesn't (a Mac's GPU process grew past 100 GB while its RSS read 2 GB).
export function topAsPs(topOut) {
  const kb = { B: 1 / 1024, K: 1, M: 1024, G: 1024 ** 2, T: 1024 ** 3 };
  return topOut.split("\n").flatMap((line) => {
    const m = line.trim().match(/^(\d+)\s+(\d+)\s+([\d.]+)([BKMGT])[+-]?$/);
    return m ? [`${m[1]} ${m[2]} ${Math.round(Number(m[3]) * kb[m[4]])}`] : [];
  }).join("\n");
}

// The browser's memory: its footprint on a Mac, else RSS.
const browserRssMb = (os = platform()) => {
  if (os === "darwin") {
    try {
      const top = execFileSync("top", ["-l", "1", "-stats", "pid,ppid,mem"], { encoding: "utf8" });
      return treeRssMb(topAsPs(top), process.pid);
    } catch {
      // (no top: RSS, as elsewhere)
    }
  }
  return treeRssMb(execFileSync("ps", ["-A", "-o", "pid=,ppid=,rss="], { encoding: "utf8" }), process.pid);
};

// One line for the terminal from a worker message, or null for nothing.
export function describe(m, quiet = false) {
  switch (m.type) {
    case "result": {
      const secs = Math.round((m.timings?.elapsed_ms || 0) / 100) / 10;
      const ok = m.status === 201 ? "read" : `sent (HTTP ${m.status})`;
      return `${ok} page ${m.page_id} in ${secs} s: ${(m.text || "").replace(/\s+/g, " ").slice(0, 70)}`;
    }
    case "routed": return quiet ? null : `sorted page ${m.page_id}`;
    // (null: the model was let go; the worker's next log says why)
    case "hosting": return m.model ? `running ${m.model}` : null;
    case "log": return quiet && !/wrong|fail|refused|couldn't|didn't/i.test(m.msg) ? null : m.msg;
    case "error": return `stopped: ${m.msg}`;
    default: return null;
  }
}

// This run's pages so far (across browser restarts): `count` adds a worker
// message to it; `tallied` puts it after a page's line; `summary` is the
// line Ctrl-C prints.
export const count = (tally, m) => {
  if (m.type === "result" && m.status === 201) tally.read += 1;
  if (m.type === "routed") tally.sorted += 1;
  return tally;
};
const pages = (n) => `${n} ${n === 1 ? "page" : "pages"}`;
export const tallied = (line, m, tally) =>
  line && (m.type === "result" || m.type === "routed") ? `${line}  [${tally.read} read, ${tally.sorted} sorted]` : line;
export const summary = (tally, since, now = Date.now()) =>
  `stopping: read ${pages(tally.read)} and sorted ${pages(tally.sorted)} in ${Math.round((now - since) / 60000)} min`;

// The worker only stops when the coordinator refuses the token; its message
// is for a browser tab ("reload the page"), so say it for a terminal.
export const refused = (msg, server) =>
  `stopped: ${server} refused the token${(msg.match(/ \(HTTP \d+\)/) || [""])[0]}; get a new one at ${server}/contribute`;

// In the page: start the worker as the /contribute hook does, and start a
// fresh one when it asks (after a GPU failure or anything unexpected).
function startInPage(cfg) {
  const spawn = (c) => {
    window.__glamWorker?.terminate();
    const w = (window.__glamWorker = new Worker("/volunteer/worker.js", { type: "module" }));
    w.onerror = (e) => {
      window.__glam({ type: "log", msg: `Reading didn't start (${e.message || "the script failed to load"}); trying again in 30 seconds` });
      w.terminate();
      setTimeout(() => spawn(c), 30_000);
    };
    w.onmessage = ({ data }) => (data.type === "restart" ? spawn(data.cfg) : window.__glam(data));
    w.postMessage(c);
  };
  spawn(cfg);
}

const stamp = () => new Date().toTimeString().slice(0, 8);
const say = (msg) => msg && console.log(`${stamp()}  ${msg}`);

// One browser's life: resolves {fatal, progressed, reason} when it ends.
async function session(o, chromium, tally) {
  mkdirSync(o.profile, { recursive: true });
  const ctx = await chromium.launchPersistentContext(o.profile, {
    channel: "chromium", // full Chromium in new headless: the real GPU, not SwiftShader
    headless: !o.headed,
    args: chromiumArgs(),
  });
  let progressed = false;
  let finish;
  const ended = new Promise((r) => (finish = r));
  const end = (x) => finish({ progressed, ...x });

  const page = ctx.pages()[0] || (await ctx.newPage());
  page.on("crash", () => end({ reason: "the browser page crashed" }));
  ctx.on("close", () => end({ reason: "the browser closed" }));
  await page.exposeFunction("__glam", (m) => {
    if (m.type === "result" || m.type === "routed") progressed = true;
    if (m.type === "error") return end({ fatal: true, reason: m.msg });
    count(tally, m);
    say(tallied(describe(m, o.quiet), m, tally));
  });

  await page.goto(`${o.server}/volunteer/index.html`);
  const gpu = await page.evaluate(async () => {
    const a = await navigator.gpu?.requestAdapter();
    return a ? [a.info?.vendor, a.info?.architecture, a.info?.description].filter(Boolean).join(" ") || "yes" : null;
  });
  say(gpu ? `WebGPU: ${gpu}` : "no WebGPU here: only models that don't need a GPU (kraken) will be fast");
  await page.evaluate(startInPage, workerConfig(o));

  const watch = setInterval(() => {
    const mb = browserRssMb();
    if (mb > o.maxRssMb) end({ reason: `the browser grew to ${mb} MB (over --max-rss-mb ${o.maxRssMb})` });
  }, 10_000);
  const result = await ended;
  clearInterval(watch);
  await ctx.close().catch(() => {});
  return result;
}

async function main() {
  let o;
  try {
    o = options(process.argv.slice(2));
  } catch (e) {
    console.error(e.message);
    process.exit(2);
  }
  if (o.help) return console.log(HELP);
  const { chromium } = await import("playwright").catch(() => {
    console.error("needs Playwright: npm install playwright && npx playwright install chromium");
    process.exit(2);
  });
  const tally = { read: 0, sorted: 0 };
  const since = Date.now();
  process.on("SIGINT", () => { say(summary(tally, since)); process.exit(0); });
  say(`reading for ${o.server} with ${o.models.join(", ")}`);

  for (let failures = 0; ;) {
    let r;
    try {
      r = await session(o, chromium, tally);
    } catch (e) {
      r = { reason: e.message.split("\n")[0], progressed: false };
    }
    if (r.fatal) {
      say(refused(r.reason, o.server));
      process.exit(1);
    }
    failures = r.progressed ? 1 : failures + 1;
    const wait = backoffMs(failures);
    say(`${r.reason}; starting a fresh browser in ${Math.round(wait / 1000)} s`);
    await new Promise((res) => setTimeout(res, wait));
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) main();
