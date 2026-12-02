// node browser_worker/bench/bench_script.mjs <port>: the crop script model in a browser vs the
// Python/onnxruntime reference (results/script_python.json, from
// router/script_reference.py) -> results/script_browser_<device>.json.
// The browser only runs the model; the coordinator votes on these per-window
// outputs (GlamScribe.RawClassification), so this compares the outputs.
import { chromium } from "playwright";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// browser_worker/results/<f>, whatever the working directory
const results = (f) => path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "results", f);
const port = process.argv[2] || 8642;
const ref = JSON.parse(fs.readFileSync(results("script_python.json"), "utf8"));
for (const device of (process.env.DEVICES || "wasm").split(",")) {
  const browser = await chromium.launch({ headless: true, channel: "chromium", args: ["--enable-unsafe-webgpu"] });
  const page = await browser.newPage();
  await page.goto(`http://127.0.0.1:${port}/browser_worker/bench/script.html?device=${device}&pages=${ref.map((r) => r.page).join(",")}`);
  await page.waitForFunction(() => window.__done, null, { timeout: 600000 });
  const res = await page.evaluate(() => window.__done);
  await browser.close();
  if (res.error) { console.log(device, res.error); continue; }
  fs.writeFileSync(results(`script_browser_${device}.json`), JSON.stringify(res, null, 2));
  const byPage = Object.fromEntries(res.results.map((r) => [r.page, r]));
  let maxd = 0, sumd = 0, nd = 0, worst = "", windows = 0;
  for (const r of ref) {
    const b = byPage[r.page];
    if (b.script.length !== r.script.length) { console.log("  window count differs", r.page, b.script.length, r.script.length); continue; }
    windows += b.script.length;
    for (const [rows, refRows] of [[b.script, r.script], [b.orientation, r.orientation_rows]])
      rows.forEach((row, i) => row.forEach((v, j) => {
        const d = Math.abs(v - refRows[i][j]); sumd += d; nd++;
        if (d > maxd) { maxd = d; worst = `${r.page} window ${i}`; }
      }));
  }
  const ms = res.results.reduce((a, r) => a + r.elapsed_ms, 0) / res.results.length;
  console.log(`${device}: ${ref.length} pages, ${windows} windows; prob |diff| mean ${(sumd / nd).toFixed(4)}, max ${maxd.toFixed(3)} (${worst}); load ${res.load_ms.toFixed(0)} ms, ${ms.toFixed(0)} ms/page`);
}
