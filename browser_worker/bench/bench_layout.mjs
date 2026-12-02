// node browser_worker/bench/bench_layout.mjs <port>: run layout.js in Chromium (wasm and webgpu) on
// the eval images and compare with GlamScribe.LayoutModel's output
// (results/layout_elixir.json, from `mix run browser_worker/bench/layout_elixir.exs`).
//   -> results/layout_browser_<device>.json
import { chromium } from "playwright";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// browser_worker/results/<f>, whatever the working directory
const results = (f) => path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "results", f);
const port = process.argv[2] || 8642;
const elixir = JSON.parse(fs.readFileSync(results("layout_elixir.json"), "utf8"));
const ref = Object.fromEntries(elixir.map((r) => [r.page, r]));
const iou = ([a, b, c, d], [e, f, g, h]) => {
  const i = Math.max(0, Math.min(c, g) - Math.max(a, e)) * Math.max(0, Math.min(d, h) - Math.max(b, f));
  return i / ((c - a) * (d - b) + (g - e) * (h - f) - i);
};
// MODEL=<path under the repo> benches another variant (e.g. a quantized one)
const model = process.env.MODEL, tag = model ? "_" + model.split("/").pop().replace(".onnx", "") : "";
for (const device of (process.env.DEVICES || "wasm,webgpu").split(",")) {
  const browser = await chromium.launch({ channel: "chromium", headless: !process.env.HEADED,
                                          args: ["--enable-unsafe-webgpu"] });
  const page = await browser.newPage();
  page.on("console", (m) => process.env.DEBUG && console.log("console:", m.text()));
  await page.goto(`http://127.0.0.1:${port}/browser_worker/bench/layout.html?device=${device}${model ? "&model=/" + model : ""}&pages=${Object.keys(ref).join(",")}`);
  await page.waitForFunction(() => window.__done, null, { timeout: 900000, polling: 1000 });
  const res = await page.evaluate(() => window.__done);
  await browser.close();
  if (res.error) { console.log(device, "ERROR", res.error); continue; }
  // agreement: same region count and labels in order, and box IoU per region
  let sameCount = 0, sameLabels = 0, ious = [], ms = [];
  for (const r of res.results) {
    const e = ref[r.page];
    ms.push(r.elapsed_ms);
    if (r.regions.length === e.regions.length) sameCount++;
    if (r.regions.map((x) => x.label).join() === e.regions.map((x) => x.label).join()) {
      sameLabels++;
      r.regions.forEach((x, i) => ious.push(iou(x.bbox, e.regions[i].bbox)));
    }
  }
  ms.sort((a, b) => a - b);
  const summary = {
    model: model || "fp32", requested: device, ran_on: res.results[0]?.device, load_ms: Math.round(res.load_ms), pages: res.results.length,
    same_count: sameCount, same_labels_in_order: sameLabels,
    mean_iou: ious.reduce((a, b) => a + b, 0) / ious.length, min_iou: Math.min(...ious),
    median_ms: ms[ms.length >> 1], p90_ms: ms[Math.floor(ms.length * 0.9)],
  };
  console.log(JSON.stringify(summary));
  fs.writeFileSync(results(`layout_browser_${device}${tag}.json`), JSON.stringify({ summary, ...res }, null, 1));
}
