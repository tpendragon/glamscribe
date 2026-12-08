// Pages per hour of the real volunteer worker (index.html + worker.js)
// against the stub coordinator, for measuring the worker's pipelining:
//
//   STUB_PAGES=<ids> STUB_IMAGE_DELAY_MS=1000 STUB_API_DELAY_MS=200 \
//     node bench/serve.mjs 8790 &
//   MODEL=tpendragon/LightOnOCR-3-1B-ONNX node bench/pipeline.mjs 8790 <label>
//
// Times each page from the worker's log: the read ("Read a page in X seconds") and
// the wall time between consecutive submitted pages, after the first (which
// carries the model load). Writes results/pipeline_<label>.json.
import fs from "node:fs";
import { chromium } from "playwright";

const [port = 8790, label = "run"] = process.argv.slice(2);
const browser = await chromium.launch({ channel: "chromium", headless: !process.env.HEADED, args: ["--enable-unsafe-webgpu"] });
const page = await browser.newPage();
const log = [];
page.on("console", (m) => {
  const text = m.text();
  if (/onnxruntime|404/.test(text)) return;
  log.push({ at: Date.now(), text });
  if (process.env.VERBOSE) console.log("  [page]", text.slice(0, 160));
});
await page.goto(`http://127.0.0.1:${port}/browser_worker/index.html`);
await page.selectOption("select[name=device]", "webgpu");
if (process.env.MODEL) await page.selectOption("select[name=model]", process.env.MODEL);
await page.click("#start");
await page.waitForFunction(() => window.__done, null, { timeout: 3600000, polling: 500 });
const done = await page.evaluate(() => window.__done);
await browser.close();
if (done.error) throw new Error(done.error);

// one "submitted" moment per page: the worker's result message
const results = done.results.map((r) => ({ page_id: r.page_id, read_ms: Math.round(r.timings.elapsed_ms), tokens: r.timings.new_tokens }));
const reads = log.filter((l) => /^Read a page in [\d.]+ seconds/.test(l.text)).map((l) => l.at);
// wall time from one page's read ending to the next page's read ending
const gaps = reads.slice(1).map((t, i) => t - reads[i]);
const steady = results.slice(1);
const wall = reads.at(-1) - reads[0];
const readSum = steady.reduce((a, r) => a + r.read_ms, 0);
const out = {
  label, pages: results.length, steady_pages: steady.length,
  wall_ms: wall, read_ms: readSum, overhead_ms_per_page: Math.round((wall - readSum) / steady.length),
  pages_per_hour: Math.round((steady.length * 3_600_000) / wall), gaps_ms: gaps, results,
};
fs.writeFileSync(new URL(`../results/pipeline_${label}.json`, import.meta.url), JSON.stringify(out, null, 2));
console.log(JSON.stringify({ ...out, gaps_ms: undefined, results: undefined }));
