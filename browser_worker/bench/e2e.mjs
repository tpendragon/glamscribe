// node browser_worker/bench/e2e.mjs <port> [device]: open index.html, press Start, wait until the
// worker has drained the stub coordinator. Start the server with
// STUB_PAGES=<page ids> so the stub has work to hand out (and STUB_PIPELINE,
// MODEL for another model).
import { chromium } from "playwright";
const [port = 8642, device = "webgpu"] = process.argv.slice(2);
const browser = await chromium.launch({ channel: "chromium", headless: !process.env.HEADED, args: ["--enable-unsafe-webgpu"] });
const page = await browser.newPage();
page.on("console", (m) => !/onnxruntime|404/.test(m.text()) && console.log("  [page]", m.text().slice(0, 200)));
await page.goto(`http://127.0.0.1:${port}/browser_worker/index.html`);
await page.selectOption("select[name=device]", device);
// MODEL=<model id> hosts that model instead of the default
if (process.env.MODEL) await page.selectOption("select[name=model]", process.env.MODEL);
await page.click("#start");
await page.waitForFunction(() => window.__done, null, { timeout: 1800000, polling: 1000 });
console.log(JSON.stringify(await page.evaluate(() => window.__done), (k, v) => (k === "text" && typeof v === "string" ? v.slice(0, 80) + "…" : v)).slice(0, 1500));
await browser.close();
