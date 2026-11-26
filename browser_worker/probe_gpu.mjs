// node probe_gpu.mjs <port>: what WebGPU adapter does each browser config get?
import { chromium, firefox, webkit } from "playwright";
const port = process.argv[2] || 8642;
const configs = [
  ["chromium headless (shell)", chromium, { headless: true, args: ["--enable-unsafe-webgpu"] }],
  ["chromium headless=new", chromium, { headless: true, channel: "chromium", args: ["--enable-unsafe-webgpu"] }],
  ["chromium headed", chromium, { headless: false, args: ["--enable-unsafe-webgpu"] }],
  ["firefox headless", firefox, { headless: true }],
  ["webkit headless", webkit, { headless: true }],
];
for (const [name, eng, opts] of configs) {
  try {
    const b = await eng.launch(opts);
    const p = await b.newPage();
    await p.goto(`http://127.0.0.1:${port}/browser_worker/router.html?pages=x`);
    const info = await p.evaluate(async () => {
      if (!navigator.gpu) return { gpu: false, coi: crossOriginIsolated, cores: navigator.hardwareConcurrency };
      const a = await navigator.gpu.requestAdapter({ powerPreference: "high-performance" });
      if (!a) return { gpu: "no adapter" };
      return { vendor: a.info?.vendor, arch: a.info?.architecture, desc: a.info?.description, fallback: a.info?.isFallbackAdapter,
               f16: a.features.has("shader-f16"), maxBuf: a.limits.maxBufferSize, maxBind: a.limits.maxStorageBufferBindingSize,
               coi: crossOriginIsolated, cores: navigator.hardwareConcurrency, ua: navigator.userAgent };
    });
    console.log(name, JSON.stringify(info));
    await b.close();
  } catch (e) { console.log(name, "ERROR", String(e).slice(0, 200)); }
}
