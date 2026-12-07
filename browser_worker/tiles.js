// Tiles for a page too dense to read in one go (a reading that ran out of
// tokens: the coordinator routes the page again with `read.mode: "tiles"`).
//
// A volunteer's model reads at most ~1540 px and 8192 tokens a call. A
// catalogue page of three columns of ~100 songs each holds more text than
// that, and shrunk to 1540 px its type is barely legible: the reading ran
// out of tokens after 8 minutes and had merged the three columns into one
// table. Read as tiles of ~1540 px at the image's own size, each column of
// the page came out whole and in order (FINDINGS.md, dense pages).
//
// Tiles are cut where a cut splits the fewest words: at each even split,
// within a fifth of a tile, the line of pixels with the fewest rows (or
// columns) inked just either side of it, ruled lines not counted as ink
// but favoured as a place to cut (a table's rules, the double rules between
// a page's columns). Tiles are read down each column of tiles, then the next.
//
//   const tiles = tileGrid(darkMask(bitmap), bitmap.width, bitmap.height, 1540)
//   // [{bbox: [x1, y1, x2, y2], label: "tile", order}] in bitmap pixels
//
// worker.js reads a dense page by its layout (`denseRegions`): text regions
// whole, in order, and only one too big to read at once in tiles.

// Dark pixels of an image (1 = ink), on a copy at most `side` px wide (for
// speed), and the factor back to the image's pixels.
export function darkMask(bitmap, side = 2400) {
  const k = Math.min(1, side / bitmap.width);
  const w = Math.max(1, Math.round(bitmap.width * k)), h = Math.max(1, Math.round(bitmap.height * k));
  const ctx = new OffscreenCanvas(w, h).getContext("2d", { willReadFrequently: true });
  ctx.drawImage(bitmap, 0, 0, w, h);
  return { ...inkOf(ctx.getImageData(0, 0, w, h).data, w, h), scale: 1 / k };
}

// RGBA pixels -> {mask, w, h}: darker than 60% of the page's median
// brightness (paper is light, of any tint; ink is dark).
export function inkOf(rgba, w, h) {
  const lum = new Uint8Array(w * h);
  const hist = new Uint32Array(256);
  for (let i = 0; i < w * h; i++) {
    const v = (rgba[4 * i] * 299 + rgba[4 * i + 1] * 587 + rgba[4 * i + 2] * 114) / 1000 | 0;
    lum[i] = v;
    hist[v]++;
  }
  let median = 0;
  for (let seen = 0; median < 255 && (seen += hist[median]) < (w * h) / 2; median++);
  const cut = median * 0.6;
  const mask = new Uint8Array(w * h);
  for (let i = 0; i < w * h; i++) mask[i] = lum[i] < cut ? 1 : 0;
  return { mask, w, h };
}

// How bad a cut is at each line of pixels across `axis` ("x": a vertical
// cut before each column; "y": a horizontal cut before each row), counting only
// [from, to) along the cut (one column of tiles): the lines along the cut
// with ink within `d` px on both sides (a word it would split), less half
// the ink of ruled lines on it (runs of ink along the cut longer than
// `run` px, not text: a fine place to cut).
export function cutCost({ mask, w, h }, axis, run, d, from = 0, to = axis === "x" ? h : w) {
  const n = axis === "x" ? w : h;
  // ink at cut position i, position j along the cut
  const at = axis === "x" ? (i, j) => mask[j * w + i] : (i, j) => mask[i * w + j];
  // ruled lines: ink runs along the cut longer than `run`
  const rule = new Float64Array(n), ruled = new Uint8Array(w * h);
  const mark = axis === "x" ? (i, j) => { ruled[j * w + i] = 1; } : (i, j) => { ruled[i * w + j] = 1; };
  const isRuled = axis === "x" ? (i, j) => ruled[j * w + i] : (i, j) => ruled[i * w + j];
  for (let i = 0; i < n; i++) {
    let streak = 0;
    for (let j = from; j <= to; j++) {
      if (j < to && at(i, j)) { streak++; continue; }
      if (streak > run) {
        rule[i] += streak;
        for (let k = j - streak; k < j; k++) mark(i, k);
      }
      streak = 0;
    }
  }
  const text = (i, j) => i >= 0 && i < n && at(i, j) && !isRuled(i, j);
  const cost = new Float64Array(n);
  for (let i = 0; i < n; i++) {
    let split = 0;
    for (let j = from; j < to; j++) {
      let before = false, after = false;
      // (a cut at i falls between i - 1 and i)
      for (let k = 1; k <= d && !(before && after); k++) {
        before ||= text(i - k, j);
        after ||= text(i + k - 1, j);
      }
      if (before && after) split++;
    }
    cost[i] = split - rule[i] / 2;
  }
  return cost;
}

// `parts - 1` cut positions in [0, n) splitting `cost` into `parts`
// roughly equal spans: each the cheapest within `window` of a span's
// length around its even split (the nearest of equals).
export function cuts(cost, parts, window = 0.2) {
  const n = cost.length, step = n / parts, out = [];
  for (let p = 1; p < parts; p++) {
    const ideal = Math.round(p * step), reach = Math.round(step * window);
    let best = ideal, bestCost = Infinity;
    for (let c = Math.max(1, ideal - reach); c <= Math.min(n - 1, ideal + reach); c++) {
      if (cost[c] < bestCost || (cost[c] === bestCost && Math.abs(c - ideal) < Math.abs(best - ideal))) {
        best = c;
        bestCost = cost[c];
      }
    }
    out.push(best);
  }
  return out;
}

// The tiles of a `w` x `h` image at most ~`tileMax` px each way, from its
// dark mask (`darkMask`): the page cut into columns, then each column into
// bands between its own lines (columns' lines don't line up), in reading
// order (down each column, then the next), in the image's own pixels.
export function tileGrid(dark, w, h, tileMax = 1540) {
  const cols = Math.max(1, Math.ceil(w / tileMax)), rows = Math.max(1, Math.ceil(h / tileMax));
  const s = dark.scale ?? w / dark.w;
  // a word's letters are within ~1/600 of a page apart
  const d = Math.max(2, Math.round(Math.max(dark.w, dark.h) / 800));
  // a rule runs past 3 lines of type (~1.2% of the page)
  const colCuts = cols > 1 ? cuts(cutCost(dark, "x", Math.round(dark.h * 0.012), d), cols) : [];
  const edges = [0, ...colCuts, dark.w];
  const xs = [0, ...colCuts.map((c) => Math.round(c * s)), w];
  const tiles = [];
  for (let c = 0; c < cols; c++) {
    const across = edges[c + 1] - edges[c];
    const rowCuts = rows > 1
      ? cuts(cutCost(dark, "y", Math.round(across * 0.25), d, edges[c], edges[c + 1]), rows) : [];
    const ys = [0, ...rowCuts.map((r) => Math.round(r * s)), h];
    for (let r = 0; r < rows; r++) {
      tiles.push({ bbox: [xs[c], ys[r], xs[c + 1], ys[r + 1]], label: "tile", score: 1, order: tiles.length });
    }
  }
  return tiles;
}

// A dense page's reading, region by region: the layout's text regions in
// its reading order, each read whole, except one too big for a reading
// (over a tile and a quarter each way in area: the catalogue's one table
// covering the page; a wide title line is read whole, shrunk), which is cut
// into tiles (`tilesOf(bbox)`, tileGrid on that region) read in their order
// in its place. Cutting the page itself
// into a grid would read a two-column page's halves across both columns
// (top-left, top-right, then the bottom): layout knows its columns.
export async function denseRegions(regions, tileMax, tilesOf) {
  const big = (b) => (b[2] - b[0]) * (b[3] - b[1]) > (tileMax * 1.25) ** 2;
  const out = [];
  for (const r of [...regions].sort((a, b) => a.order - b.order)) {
    const parts = big(r.bbox) ? await tilesOf(r.bbox) : [r];
    for (const p of parts) out.push({ ...r, bbox: p.bbox, order: out.length, ...(parts.length > 1 ? { tile: true } : {}) });
  }
  return out;
}

// tileGrid on one region of `bitmap` ([x1, y1, x2, y2]), in `bitmap`'s pixels
export async function regionTiles(bitmap, [x1, y1, x2, y2], tileMax) {
  const w = x2 - x1, h = y2 - y1;
  const crop = await createImageBitmap(bitmap, x1, y1, w, h);
  const tiles = tileGrid(darkMask(crop), w, h, tileMax);
  crop.close();
  return tiles.map((t) => ({ ...t, bbox: [t.bbox[0] + x1, t.bbox[1] + y1, t.bbox[2] + x1, t.bbox[3] + y1] }));
}

// The outermost of `regions` (text ones, `isText`): a region inside another
// is read as part of it. (Region mode reads the other way, the parts rather
// than their container; but a dense page's table holds the headings layout
// also found in it, and read as parts, the table itself is lost.)
export function outermost(regions, isText = () => true, tol = 6) {
  const text = regions.filter((r) => isText(r) && r.bbox[2] - r.bbox[0] >= 8 && r.bbox[3] - r.bbox[1] >= 8);
  const inside = (a, b) => a[0] >= b[0] - tol && a[1] >= b[1] - tol && a[2] <= b[2] + tol && a[3] <= b[3] + tol;
  // (of two the same, the first)
  return text.filter((r, i) => !text.some((o, j) => o !== r && inside(r.bbox, o.bbox) &&
    (!inside(o.bbox, r.bbox) || j < i)));
}

// What to read of a dense page (`bitmap`, upright): `denseRegions` of the
// layout's outermost text regions (`isText`: ocr.js TEXT_LABELS), or with no
// layout or no text regions, the page in tiles.
export async function denseTiles(bitmap, layoutRegions, tileMax, isText = () => true) {
  const text = outermost(layoutRegions || [], isText);
  if (!text.length) return tileGrid(darkMask(bitmap), bitmap.width, bitmap.height, tileMax);
  return denseRegions(text, tileMax, (b) => regionTiles(bitmap, b, tileMax));
}
