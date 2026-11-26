// node bench_ocr.mjs <port> <device> <dtype> <maxSide> <pages> [model]
// Runs glm.html in Chromium (new headless, real GPU) and samples the browser's
// total RSS with `ps` every 500 ms. Writes results/ocr_<tag>.json.
import { chromium } from "playwright";
import { execSync } from "node:child_process";
import fs from "node:fs";
const [port, device, dtype, maxSide, pages, model = "onnx-community/GLM-OCR-ONNX"] = process.argv.slice(2);
const tag = `${model.split("/")[1]}_${device}_${dtype.startsWith("{") ? "mixed" : dtype}_${maxSide}${process.env.TAG ? "_" + process.env.TAG : ""}`;
const dir = fs.mkdtempSync("/tmp/pw-ocr-");
const ctx = await chromium.launchPersistentContext(dir, {
  channel: "chromium", headless: !process.env.HEADED,
  args: ["--enable-unsafe-webgpu", "--js-flags=--max-old-space-size=8192"],
});
// Sum RSS (KB) of every process that belongs to this browser profile
// (the browser, renderer and GPU processes all carry --user-data-dir).
let peakKB = 0;
const sample = () => {
  try {
    const out = execSync(`ps -axo rss=,command= | grep -F -- "${dir}" | grep -v grep`).toString();
    const kb = out.trim().split("\n").reduce((a, l) => a + parseInt(l), 0);
    peakKB = Math.max(peakKB, kb);
  } catch {}
};
const timer = setInterval(sample, 500);
const page = ctx.pages()[0] || (await ctx.newPage());
page.on("console", (m) => console.log("  [page]", m.text().slice(0, 300)));
page.on("pageerror", (e) => console.log("  [pageerror]", String(e).slice(0, 500)));
const url = `http://127.0.0.1:${port}/browser_worker/glm.html?` + new URLSearchParams({ model, device, dtype, maxSide, pages, maxNewTokens: process.env.MAX_NEW || 2048 });
await page.goto(url);
await page.waitForFunction(() => window.__done, null, { timeout: Number(process.env.TIMEOUT || 1800000), polling: 1000 }).catch(async (e) => {
  console.log("TIMEOUT", e.message);
});
const res = (await page.evaluate(() => window.__done || { error: "timeout", results: window.__progress })) ?? {};
clearInterval(timer);
res.peak_rss_mb = Math.round(peakKB / 1024);
await ctx.close();
fs.rmSync(dir, { recursive: true, force: true });
fs.writeFileSync(`results/ocr_${tag}.json`, JSON.stringify(res, null, 2));
console.log(tag, res.error ? "ERROR " + res.error.slice(0, 400) : `load ${res.load_ms?.toFixed(0)} ms`, `peak RSS ${res.peak_rss_mb} MB`);
