// node browser_worker/bench/bench_router.mjs <port> -> results/router_browser_<engine>_<device>_<quality>.json
import { chromium, firefox, webkit } from "playwright";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// browser_worker/results/<f>, whatever the working directory
const results = (f) => path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "results", f);
const port = process.argv[2] || 8642;
const engines = { chromium, firefox, webkit };
const elixir = JSON.parse(fs.readFileSync(results("router_elixir.json"), "utf8"));
const pages = elixir.map((r) => r.page);
const runs = (process.env.RUNS || "chromium:wasm:high,chromium:wasm:low,chromium:webgpu:high").split(",");
for (const run of runs) {
  const [eng, device, quality] = run.split(":");
  const args = eng === "chromium" ? ["--enable-unsafe-webgpu", "--enable-features=Vulkan"] : [];
  // channel "chromium" = full Chromium in new headless mode (real Metal GPU); the
  // default headless shell only gets SwiftShader (software WebGPU).
  const channel = eng === "chromium" && !process.env.SHELL_MODE ? "chromium" : undefined;
  const browser = await engines[eng].launch({ headless: !process.env.HEADED, channel, args });
  const page = await browser.newPage();
  page.on("console", (m) => process.env.DEBUG && console.log("console:", m.text()));
  await page.goto(`http://127.0.0.1:${port}/browser_worker/bench/router.html?device=${device}&quality=${quality}&pages=${pages.join(",")}`);
  await page.waitForFunction(() => window.__done, null, { timeout: 300000 });
  const res = await page.evaluate(() => window.__done);
  await browser.close();
  fs.writeFileSync(results(`router_browser_${eng}${channel ? "" : "-shell"}_${device}_${quality}.json`), JSON.stringify(res, null, 2));
  console.log(run, res.error || `load ${res.load_ms.toFixed(0)}ms, n=${res.results.length}`);
}
