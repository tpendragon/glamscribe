// A stand-in for the Phoenix volunteer API (GlamScribeWeb.Api.WorkController),
// just enough to exercise index.html end to end:
//
//   GET  /stub/api/v1/demand            -> pages waiting for STUB_PIPELINE
//   POST /stub/api/v1/leases            -> 200 "ocr" work unit | 204 no work
//   POST /stub/api/v1/leases/:page_id   -> 201 {id, status}
//   GET  /stub/iiif/:page/full/...      -> the eval image (a fake IIIF service;
//                                          ignores the size and returns the original)
//
// Pages offered = STUB_PAGES env: comma separated eval page ids, each
// optionally "=mode:px[:page_px[:max_pixels]]" for the route's read options
// (PageRouter.read_options/2), e.g.
// STUB_PAGES=ru_print__acc0fabb_005=page:1540,el_print__72a9f7ec_000=regions:1540:1024.
// STUB_PIPELINE names the routed pipeline (default browser-lighton3-1b).
// STUB_TASK=route hands out route units instead (the worker posts the raw
// outputs of its routing models, which land in the submissions file).
// Submissions are appended to results/stub_submissions.json.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const TOKEN = "spike-token";
const specs = (process.env.STUB_PAGES || "en_typescript__e7b4db01_001").split(",");
const pages = specs.map((s) => s.split("=")[0]);
const reads = specs.map((s) => {
  const [mode, px, pagePx, maxPixels] = (s.split("=")[1] || "").split(":");
  return mode
    ? { mode, max_side: Number(px || 1024), ...(pagePx && { page_max_side: Number(pagePx) }),
        ...(maxPixels && { max_pixels: Number(maxPixels) }) }
    : undefined;
});
const PIPELINE = process.env.STUB_PIPELINE || "browser-lighton3-1b";
const ROUTE = process.env.STUB_TASK === "route";
// STUB_IMAGE_DELAY_MS / STUB_API_DELAY_MS: answer images / API calls that
// much later, as a real IIIF server (0.6-1.5 s for a reading-size image)
// and the coordinator (~0.2 s) do, for pipelining benchmarks (pipeline.mjs)
const IMAGE_DELAY = Number(process.env.STUB_IMAGE_DELAY_MS || 0);
const API_DELAY = Number(process.env.STUB_API_DELAY_MS || 0);
const leased = new Set();
const done = new Set();

const json = (res, code, body) => {
  res.writeHead(code, { "Content-Type": "application/json" });
  res.end(body === undefined ? "" : JSON.stringify(body));
};

export function handleStub(req, res, url, port) {
  const delay = url.pathname.startsWith("/stub/iiif/") ? IMAGE_DELAY : API_DELAY;
  if (delay) return void setTimeout(() => answer(req, res, url, port), delay);
  answer(req, res, url, port);
}

function answer(req, res, url, port) {
  const p = url.pathname.replace(/^\/stub/, "");

  const iiif = p.match(/^\/iiif\/([^/]+)\//);
  if (iiif) {
    const file = path.join(HERE, "..", "..", "evals", "images", path.basename(iiif[1]) + ".jpg");
    if (!fs.existsSync(file)) return json(res, 404, { error: "not_found" });
    res.writeHead(200, { "Content-Type": "image/jpeg" });
    return fs.createReadStream(file).pipe(res);
  }

  if (req.headers.authorization !== `Bearer ${TOKEN}`) return json(res, 401, { error: "unauthorized" });

  if (req.method === "GET" && p === "/api/v1/demand") {
    const waiting = pages.filter((pg) => !leased.has(pg) && !done.has(pg)).length;
    if (ROUTE) return json(res, 200, { to_route: waiting, sorters: 1, pipelines: [] });
    return json(res, 200, { to_route: 0, pipelines: waiting ? [{ pipeline: PIPELINE, waiting }] : [] });
  }

  if (req.method === "POST" && p === "/api/v1/leases") {
    const i = pages.findIndex((pg) => !leased.has(pg) && !done.has(pg));
    if (i < 0) return json(res, 204);
    leased.add(pages[i]);
    return json(res, 200, {
      page_id: i + 1, item_id: 1, canvas_index: i, canvas_id: pages[i],
      image_service: `http://127.0.0.1:${port}/stub/iiif/${pages[i]}`,
      expected_scripts: ["latin"], direction: "ltr",
      ...(ROUTE ? { task: "route", route: null }
        : { task: "ocr", route: { pipeline: PIPELINE, rotate: 0, ...(reads[i] && { read: reads[i] }) } }),
    });
  }

  const submit = p.match(/^\/api\/v1\/leases\/(\d+)$/);
  if (req.method === "POST" && submit) {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      const page = pages[Number(submit[1]) - 1];
      if (!page || !leased.has(page)) return json(res, 409, { error: "not_leased" });
      leased.delete(page); done.add(page);
      const out = path.join(HERE, "..", "results", "stub_submissions.json");
      const all = fs.existsSync(out) ? JSON.parse(fs.readFileSync(out, "utf8")) : [];
      all.push({ page, received_at: new Date().toISOString(), ...JSON.parse(body) });
      fs.writeFileSync(out, JSON.stringify(all, null, 2));
      json(res, 201, { id: all.length, status: "accepted" });
    });
    return;
  }
  json(res, 404, { error: "not_found" });
}
