// Volunteer worker loop, run as a Web Worker so the page stays responsive.
//
// Speaks the coordinator protocol from OcrRunnerWeb.Api.WorkController:
//   POST {coordinator}/api/v1/leases           -> 200 work unit | 204 nothing to do
//   POST {coordinator}/api/v1/leases/:page_id  <- {text, regions, pipeline, provenance}
//
// The page (index.html) sends one message to start:
//   {coordinator, token, model, device, dtype, maxSide, once}
// and we report back with {type: "log" | "result" | "done" | "error", ...}.
import { loadOcr, RUNTIME } from "./ocr.js";

const say = (msg) => postMessage({ type: "log", msg });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

onmessage = async ({ data: cfg }) => {
  try {
    await run(cfg);
  } catch (e) {
    postMessage({ type: "error", msg: String(e?.stack || e) });
  }
};

async function run({ coordinator, token, model, device, dtype, maxSide = 1024, once = false }) {
  // Small helper: POST JSON to the coordinator with our bearer token.
  const post = (path, body = {}) =>
    fetch(coordinator + path, {
      method: "POST",
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });

  say(`loading ${model} (${device}/${dtype})…`);
  const ocr = await loadOcr({ model, device, dtype });
  say(`model ready in ${(ocr.load_ms / 1000).toFixed(1)} s`);

  while (true) {
    // 1. lease a page
    const lease = await post("/api/v1/leases");
    if (lease.status === 204) {
      if (once) break;
      say("no work; retrying in 30 s");
      await sleep(30_000);
      continue;
    }
    if (!lease.ok) throw new Error(`lease failed: HTTP ${lease.status}`);
    const unit = await lease.json();
    say(`leased page ${unit.page_id} (${unit.canvas_id})`);

    // 2. fetch the page image from its IIIF image service
    const imageUrl = `${unit.image_service}/full/!1600,1600/0/default.jpg`;
    const image = await (await fetch(imageUrl)).blob();

    // 3. OCR it
    const r = await ocr.recognize(image, { maxSide });
    say(`page ${unit.page_id}: ${r.new_tokens} tokens in ${(r.elapsed_ms / 1000).toFixed(1)} s`);

    // 4. submit the result
    const res = await post(`/api/v1/leases/${unit.page_id}`, {
      text: r.text,
      regions: [], // whole-page OCR; no layout step in the browser yet
      pipeline: "browser-glm",
      provenance: {
        runtime: RUNTIME, model, device, dtype,
        elapsed_ms: Math.round(r.elapsed_ms),
        image_size: r.image_size,
        new_tokens: r.new_tokens,
        user_agent: navigator.userAgent,
      },
    });
    const body = await res.json().catch(() => ({}));
    postMessage({ type: "result", page_id: unit.page_id, status: res.status, body, text: r.text, timings: r });
  }
  postMessage({ type: "done" });
}
