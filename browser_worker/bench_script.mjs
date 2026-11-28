// node bench_script.mjs <port>: the crop script model in a browser vs the
// Python/onnxruntime reference (results/script_python.json, from
// router/script_reference.py) -> results/script_browser_<device>.json
import { chromium } from "playwright";
import fs from "node:fs";
const port = process.argv[2] || 8642;
const ref = JSON.parse(fs.readFileSync("results/script_python.json", "utf8"));
for (const device of (process.env.DEVICES || "wasm").split(",")) {
  const browser = await chromium.launch({ headless: true, channel: "chromium", args: ["--enable-unsafe-webgpu"] });
  const page = await browser.newPage();
  await page.goto(`http://127.0.0.1:${port}/browser_worker/script.html?device=${device}&pages=${ref.map((r) => r.page).join(",")}`);
  await page.waitForFunction(() => window.__done, null, { timeout: 600000 });
  const res = await page.evaluate(() => window.__done);
  await browser.close();
  if (res.error) { console.log(device, res.error); continue; }
  fs.writeFileSync(`results/script_browser_${device}.json`, JSON.stringify(res, null, 2));
  const byPage = Object.fromEntries(res.results.map((r) => [r.page, r]));
  let same = 0;
  for (const r of ref) {
    const b = byPage[r.page];
    const ok = JSON.stringify(b.scripts) === JSON.stringify(r.router_scripts) && b.rotate === r.rotate;
    same += ok;
    if (!ok) console.log("  differs", r.page, "py", r.router_scripts, r.rotate, r.shares, "| js", b.scripts, b.rotate, b.shares);
  }
  const ms = res.results.reduce((a, r) => a + r.elapsed_ms, 0) / res.results.length;
  console.log(`${device}: ${same}/${ref.length} same decision, load ${res.load_ms.toFixed(0)} ms, ${ms.toFixed(0)} ms/page`);
}
