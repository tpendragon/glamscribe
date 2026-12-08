// node browser_worker/bench/bench_ocr.mjs <port> <device> <dtype> <maxSide> <pages> [model]
// env: MAX_RSS_MB=20000 (kill the browser above this), CHROME_ARGS (more browser flags), REGIONS=1 (layout, then each text region read separately; Kraken: KRAKEN_REGIONS=assign|crop) TILES=1 (a dense page in tiles, MAX_NEW tokens each) CROP_MAX=1540, BUFFER_CACHE=lazyRelease|disabled|simple|bucket, TAG, MAX_NEW, HEADED
// Runs bench_ocr.html in Chromium (new headless, real GPU) and samples the browser's
// total RSS with `ps` every 500 ms. Writes browser_worker/results/ocr_<tag>.json.
import { chromium } from "playwright";
import { execSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// browser_worker/results/<f>, whatever the working directory
const results = (f) => path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "results", f);
const [port, device, dtype, maxSide, pages, model = "onnx-community/GLM-OCR-ONNX"] = process.argv.slice(2);
const tag = `${model.split("/")[1]}_${device}_${dtype.startsWith("{") ? "mixed" : dtype}_${process.env.TILES ? "tiles" + (process.env.CROP_MAX || 1540) : process.env.REGIONS ? "regions" + (process.env.CROP_MAX || 1540) : maxSide}${process.env.TAG ? "_" + process.env.TAG : ""}`;
const dir = fs.mkdtempSync("/tmp/pw-ocr-");
const ctx = await chromium.launchPersistentContext(dir, {
  channel: "chromium", headless: !process.env.HEADED,
  // CHROME_ARGS: more flags, e.g. --use-webgpu-adapter=swiftshader (WebGPU on
  // the CPU, as headless Chromium gives a machine with no GPU)
  args: ["--enable-unsafe-webgpu", "--js-flags=--max-old-space-size=8192",
         ...(process.env.CHROME_ARGS ? process.env.CHROME_ARGS.split(" ") : [])],
});
// Sum RSS (KB) of every process that belongs to this browser profile
// (the browser, renderer and GPU processes all carry --user-data-dir).
let peakKB = 0, curKB = 0, killed = false, curByType = {};
const MAX_RSS_MB = Number(process.env.MAX_RSS_MB || 20000);
const trace = []; // [seconds since start, MB] at each page boundary
const t0 = Date.now();
const sample = () => {
  try {
    const out = execSync(`ps -axo rss=,command= | grep -F -- "${dir}" | grep -v grep`).toString();
    const lines = out.trim().split("\n");
    const kb = lines.reduce((a, l) => a + parseInt(l), 0);
    curKB = kb;
    // per process type (browser, renderer, gpu-process, utility), in MB
    curByType = {};
    for (const l of lines) {
      const t = l.match(/--type=([a-z-]+)/)?.[1] || "browser";
      curByType[t] = (curByType[t] || 0) + Math.round(parseInt(l) / 1024);
    }
    peakKB = Math.max(peakKB, kb);
    // hard memory guard: a runaway page must never take the machine down
    if (kb / 1024 > MAX_RSS_MB && !killed) {
      killed = true;
      console.log(`MEMORY GUARD: browser RSS ${Math.round(kb / 1024)} MB > ${MAX_RSS_MB} MB; killing it`);
      try { execSync(`pkill -9 -f -- "${dir}"`); } catch {}
    }
  } catch {}
};
const timer = setInterval(sample, 500);
const page = ctx.pages()[0] || (await ctx.newPage());
page.on("console", (m) => console.log("  [page]", m.text().slice(0, 300)));
page.on("pageerror", (e) => console.log("  [pageerror]", String(e).slice(0, 500)));
const url = `http://127.0.0.1:${port}/browser_worker/bench/bench_ocr.html?` + new URLSearchParams({ model, device, dtype, maxSide, pages, maxNewTokens: process.env.MAX_NEW || 2048,
  regions: process.env.REGIONS || "", tiles: process.env.TILES || "", cropMax: process.env.CROP_MAX || 1540, bufferCache: process.env.BUFFER_CACHE || "",
  cropPixels: process.env.CROP_PIXELS || "", krakenRegions: process.env.KRAKEN_REGIONS || "", dry: process.env.DRY || "", dryAllowed: process.env.DRY_ALLOWED || "", pageMax: process.env.PAGE_MAX || "", maxPixels: process.env.MAX_PIXELS || "", prompt: process.env.PROMPT || "" });
await page.goto(url);
// the WebGPU adapter the page got (SwiftShader: on the CPU)
console.log("WebGPU adapter:", await page.evaluate(async () => {
  const a = await navigator.gpu?.requestAdapter();
  return a ? JSON.stringify({ vendor: a.info?.vendor, architecture: a.info?.architecture, description: a.info?.description }) : "none";
}).catch((e) => String(e)));
let seen = 0;
const tracer = setInterval(async () => {
  const n = await page.evaluate(() => (window.__progress || []).length).catch(() => seen);
  if (n !== seen) {
    seen = n;
    trace.push([Math.round((Date.now() - t0) / 1000), n, Math.round(curKB / 1024), curByType]);
    // save as we go, so a crash or the memory guard loses nothing
    const partial = await page.evaluate(() => window.__progress).catch(() => null);
    if (partial) fs.writeFileSync(results(`ocr_${tag}.partial.json`), JSON.stringify({ results: partial, rss_trace: trace }, null, 2));
  }
}, 1000);
page.on("crash", () => console.log("PAGE CRASHED"));
await page.waitForFunction(() => window.__done, null, { timeout: Number(process.env.TIMEOUT || 1800000), polling: 1000 }).catch(async (e) => {
  console.log("TIMEOUT", e.message);
});
const res = (await page.evaluate(() => window.__done || { error: "timeout", results: window.__progress }).catch(() => null))
  ?? { error: killed ? "killed by memory guard" : "browser crashed",
       ...JSON.parse(fs.existsSync(results(`ocr_${tag}.partial.json`)) ? fs.readFileSync(results(`ocr_${tag}.partial.json`)) : "{}") };
clearInterval(timer);
clearInterval(tracer);
res.rss_trace = trace; // [s, pages done, MB, {process type: MB}]
res.peak_rss_mb = Math.round(peakKB / 1024);
await ctx.close().catch(() => {});
fs.rmSync(dir, { recursive: true, force: true });
fs.writeFileSync(results(`ocr_${tag}.json`), JSON.stringify(res, null, 2));
fs.rmSync(results(`ocr_${tag}.partial.json`), { force: true });
console.log(tag, res.error ? "ERROR " + res.error.slice(0, 400) : `load ${res.load_ms?.toFixed(0)} ms`, `peak RSS ${res.peak_rss_mb} MB`);
