// Layout detection (layout.js) in its own thread, for worker.js.
//
// The layout model runs on WASM, which holds its thread for the whole run
// (~1.3 s a page). In the reading worker's thread that stalls the reading
// model's token loop, so the next page's layout couldn't be done during
// this page's read. Here it runs beside it.
//
//   -> {id, url}            load the model (once)
//   -> {id, bitmap}         detect on an ImageBitmap (transferred)
//   <- {id, result} | {id, error}
import { loadLayout, detect } from "./layout.js";

let loaded = null;

onmessage = async ({ data: { id, url, bitmap } }) => {
  try {
    if (url) {
      loaded ||= loadLayout("wasm", url);
      postMessage({ id, result: await loaded });
    } else {
      await loaded;
      postMessage({ id, result: await detect(bitmap) });
    }
  } catch (e) {
    // a failed load can be tried again
    if (url) loaded = null;
    postMessage({ id, error: String(e?.message || e) });
  } finally {
    bitmap?.close();
  }
};
