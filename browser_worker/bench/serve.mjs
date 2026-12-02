// Tiny static file server for the benches (no dependencies).
//
//   node browser_worker/bench/serve.mjs [port]
//
// Serves the repo root read-only so pages can fetch router/model/*.onnx and
// evals/images/*.jpg. Sends COOP/COEP headers so the browser enables
// SharedArrayBuffer (multi-threaded WASM in onnxruntime-web).
//
// Also includes a stub of the coordinator API (see stub.mjs) under /stub/
// so the end-to-end page can be exercised without the Phoenix app.
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { handleStub } from "./stub.mjs";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const PORT = Number(process.argv[2] || 8642);
const TYPES = {
  ".html": "text/html", ".js": "text/javascript", ".mjs": "text/javascript",
  ".json": "application/json", ".wasm": "application/wasm", ".onnx": "application/octet-stream",
  ".jpg": "image/jpeg", ".png": "image/png", ".md": "text/plain; charset=utf-8",
};

http.createServer(async (req, res) => {
  res.setHeader("Cross-Origin-Opener-Policy", "same-origin");
  res.setHeader("Cross-Origin-Embedder-Policy", "require-corp");
  res.setHeader("Cross-Origin-Resource-Policy", "cross-origin");
  const url = new URL(req.url, "http://x");
  if (url.pathname.startsWith("/stub/")) return handleStub(req, res, url, PORT);

  // the coordinator's model routes (GlamScribeWeb.Endpoint)
  const pathname = decodeURIComponent(url.pathname)
    .replace(/^\/models\/layout\//, "/model_server/models/")
    .replace(/^\/models\/router\//, "/router/model/");
  const file = path.join(ROOT, pathname);
  if (!file.startsWith(ROOT)) { res.writeHead(403); return res.end(); }
  // NO_LOCAL_MODELS=1: act like a coordinator without our builds, so the
  // worker fetches them from the Hugging Face Hub as a volunteer would
  if (process.env.NO_LOCAL_MODELS && pathname.startsWith("/browser_worker/models/tpendragon/")) {
    res.writeHead(404); return res.end("not found");
  }
  fs.stat(file, (err, st) => {
    if (err || !st.isFile()) { console.log("404", url.pathname); res.writeHead(404); return res.end("not found"); }
    res.writeHead(200, { "Content-Type": TYPES[path.extname(file)] || "application/octet-stream",
                         "Content-Length": st.size });
    fs.createReadStream(file).pipe(res);
  });
}).listen(PORT, "127.0.0.1", () => console.log(`serving ${ROOT} on http://127.0.0.1:${PORT}`));
