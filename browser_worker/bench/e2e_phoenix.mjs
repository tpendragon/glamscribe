// node browser_worker/bench/e2e_phoenix.mjs <token> [base] [model]: run the browser worker served by Phoenix
// (/volunteer/index.html) against the real coordinator until it runs out of work.
import { chromium } from "playwright";
const [token, base = "http://localhost:4000", model = "tpendragon/LightOnOCR-3-1B-ONNX"] = process.argv.slice(2);
const browser = await chromium.launch({ channel: "chromium", headless: !process.env.HEADED, args: ["--enable-unsafe-webgpu"] });
const page = await browser.newPage();
page.on("console", (m) => !/onnxruntime|404/.test(m.text()) && console.log("  [page]", m.text().slice(0, 200)));
await page.goto(`${base}/volunteer/index.html`);
await page.fill("input[name=coordinator]", "/");
await page.fill("input[name=token]", token);
await page.selectOption("select[name=device]", "webgpu");
await page.selectOption("select[name=model]", model);
await page.click("#start");
await page.waitForFunction(() => window.__done, null, { timeout: 3600000, polling: 2000 });
console.log(JSON.stringify(await page.evaluate(() => window.__done), (k, v) => (k === "text" ? v.slice(0, 60) + "…" : v)).slice(0, 3000));
await browser.close();
