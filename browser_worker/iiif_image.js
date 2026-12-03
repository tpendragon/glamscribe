// A IIIF image at about `maxSide` px on its longest side, from any image
// server. Most servers make any size (`full/!N,N`), so that's asked first: one
// request. A level 0 server (Columbia's, for one) only serves the sizes and
// tiles its info.json lists and answers 404 to anything else; then the plan
// comes from info.json (planImage): a listed size big enough, else the tiles
// at the nearest scale stitched together, else the largest listed size.
// Mirrors GlamScribe.IIIF.fetch_sized/3 on the command line.

export const sizedUrl = (service, side) => `${service}/full/!${side},${side}/0/default.jpg`;

// The side to ask for: `side`, but never more than the image's own longest
// side when its size is known. Some servers (TAMU's) refuse to upscale (403).
// Mirrors GlamScribe.IIIF.fit/3.
export const fitSide = (side, w, h) => (w > 0 && h > 0 ? Math.min(side, Math.max(w, h)) : side);

// within this of the size asked for is close enough (OCR reads worse from a
// smaller image: for 1600 px, Columbia's listed 1280 isn't, and tiles are)
const NEAR = 0.95;
// more tiles than this and a coarser scale is used
const MAX_TILES = 120;

const isV3 = (info) => JSON.stringify(info["@context"] || "").includes("image/3");

// how a size is written: Image API 3 asks for `w,h`, 2 for `w,`
const sizeParam = (info, w, h) => (isV3(info) ? `${w},${h}` : `${w},`);

const longest = (s) => Math.max(s.width, s.height);

/**
 * How to get the image from what `info.json` says the server offers:
 *   {kind: "size", url, width, height}
 *   {kind: "tiles", width, height, tiles: [{url, x, y, w, h}], preview}  (x..h
 *     in the stitched image's pixels; width × height is its size; preview: a
 *     URL to show for it)
 * or null when it offers nothing usable.
 */
export function planImage(service, info, maxSide) {
  const W = info.width, H = info.height;
  if (!(W > 0 && H > 0)) return null;
  const want = Math.min(maxSide, Math.max(W, H));
  const sizes = [...(info.sizes || [])].filter((s) => s.width > 0 && s.height > 0)
    .sort((a, b) => longest(a) - longest(b));
  const sized = (s) => ({ kind: "size", width: s.width, height: s.height,
    url: `${service}/full/${sizeParam(info, s.width, s.height)}/0/default.jpg` });

  const enough = sizes.find((s) => longest(s) >= want * NEAR);
  if (enough) return sized(enough);

  const t = (info.tiles || [])[0];
  if (t?.width > 0) {
    const tw = t.width, th = t.height || t.width;
    const factors = [...(t.scaleFactors || [1])].filter((f) => f >= 1).sort((a, b) => a - b);
    const count = (f) => Math.ceil(W / (tw * f)) * Math.ceil(H / (th * f));
    // the coarsest scale still big enough, within the tile budget
    let f = [...factors].reverse().find((f) => Math.max(W, H) / f >= want * NEAR) ?? factors[0];
    while (count(f) > MAX_TILES && factors.some((g) => g > f)) f = factors.find((g) => g > f);
    const tiles = [];
    for (let y = 0; y < H; y += th * f) {
      for (let x = 0; x < W; x += tw * f) {
        const rw = Math.min(tw * f, W - x), rh = Math.min(th * f, H - y);
        const w = Math.ceil(rw / f), h = Math.ceil(rh / f);
        tiles.push({ x: x / f, y: y / f, w, h,
          url: `${service}/${x},${y},${rw},${rh}/${sizeParam(info, w, h)}/0/default.jpg` });
      }
    }
    // something to show for it: the largest listed size, else a tile
    const preview = sizes.length ? sized(sizes[sizes.length - 1]).url : tiles[0].url;
    return { kind: "tiles", width: Math.ceil(W / f), height: Math.ceil(H / f), tiles, preview };
  }

  if (sizes.length) return sized(sizes[sizes.length - 1]);
  return { kind: "size", width: W, height: H,
    url: `${service}/full/${isV3(info) ? "max" : "full"}/0/default.jpg` };
}

// the tiles drawn onto one canvas, scaled so the longest side is at most maxSide
export async function stitch(plan, maxSide, get) {
  const scale = Math.min(1, maxSide / Math.max(plan.width, plan.height));
  const canvas = new OffscreenCanvas(Math.round(plan.width * scale), Math.round(plan.height * scale));
  const ctx = canvas.getContext("2d");
  let next = 0;
  // a few at a time, as a viewer would
  await Promise.all(Array.from({ length: 6 }, async () => {
    while (next < plan.tiles.length) {
      const t = plan.tiles[next++];
      const bitmap = await createImageBitmap(await get(t.url));
      ctx.drawImage(bitmap, t.x * scale, t.y * scale, t.w * scale, t.h * scale);
      bitmap.close?.();
    }
  }));
  return canvas.convertToBlob({ type: "image/jpeg", quality: 0.92 });
}

// A library's stand-in for an image it won't serve (Columbia redirects to
// `.../placeholder:unavailable/...`): not a page to read.
const PLACEHOLDER = /\/placeholder(:|%3A)/i;

// An image the library can't give us: the page should be skipped, not read.
export class ImageUnavailable extends Error {}

const host = (url) => { try { return new URL(url).host; } catch { return url; } };

/**
 * `f(url)`, again after a pause when the request fails outright (fetch
 * throws: a dropped connection or timeout, as a busy library's throttling
 * causes). HTTP errors are answers, returned as they are. The last failure
 * names the library and URL (a bare "Failed to fetch" doesn't).
 */
export async function fetchRetry(f, url, { tries = 3, wait = (ms) => new Promise((r) => setTimeout(r, ms)) } = {}) {
  for (let i = 1; ; i++) {
    try {
      const res = await f(url);
      if (res.url && PLACEHOLDER.test(res.url)) {
        throw new ImageUnavailable(`${host(url)} has no image for this page (it served a placeholder): ${url}`);
      }
      return res;
    } catch (e) {
      if (e instanceof ImageUnavailable) throw e;
      if (i >= tries) {
        throw new ImageUnavailable(`couldn't reach ${host(url)} (${e?.message || e}) after ${tries} tries: ${url}`);
      }
      await wait(2000 * 2 ** (i - 1));
    }
  }
}

/**
 * The image as `{blob, url}`: `url` is one to show for it (a stitched
 * image has none of its own; see planImage's `preview`).
 * Throws ImageUnavailable when the library can't serve it.
 * `opts.fetch`, `opts.stitch` and `opts.wait` are for tests.
 */
export async function fetchImage(service, maxSide, opts = {}) {
  const raw = opts.fetch || fetch;
  const f = (url) => fetchRetry(raw, url, opts.wait ? { wait: opts.wait } : {});
  const join = opts.stitch || stitch;
  const get = async (url) => {
    const res = await f(url);
    if (!res.ok) throw new Error(`image request failed: HTTP ${res.status} (${url})`);
    return res.blob();
  };

  const first = sizedUrl(service, maxSide);
  const res = await f(first);
  if (res.ok) return { blob: await res.blob(), url: first };
  // only a refusal of the size is worth a second look; anything else (the
  // server down, the image gone) is the page's error
  if (![400, 403, 404, 501].includes(res.status)) {
    throw new Error(`image request failed: HTTP ${res.status} (${first})`);
  }

  const infoRes = await f(`${service}/info.json`);
  if (!infoRes.ok) throw new Error(`image request failed: HTTP ${res.status} (${first}); no info.json`);
  const plan = planImage(service, await infoRes.json(), maxSide);
  if (!plan) throw new Error(`image request failed: HTTP ${res.status} (${first}); info.json offers no size`);
  if (plan.kind === "size") return { blob: await get(plan.url), url: plan.url };
  return { blob: await join(plan, maxSide, get), url: plan.preview };
}
