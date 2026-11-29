// node browser_worker/bench/score_layout.mjs browser_worker/results/layout_browser_*.json:
// order-independent agreement with results/layout_elixir.json (the fp32 model via Ortex). A reference region
// counts as found if a region with the same label overlaps it at IoU >= 0.5
// (greedy, one-to-one). Reports precision/recall/F1 over all regions and the
// mean IoU of matched pairs, overall and for text-like regions only.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// browser_worker/results/<f>, whatever the working directory
const results = (f) => path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "results", f);
const ref = Object.fromEntries(JSON.parse(fs.readFileSync(results("layout_elixir.json"), "utf8")).map((r) => [r.page, r]));
const iou = ([a, b, c, d], [e, f, g, h]) => {
  const i = Math.max(0, Math.min(c, g) - Math.max(a, e)) * Math.max(0, Math.min(d, h) - Math.max(b, f));
  return i / ((c - a) * (d - b) + (g - e) * (h - f) - i);
};
const TEXT = new Set(["text", "heading", "title", "caption", "footnote", "reference", "toc", "vertical_text"]);
for (const file of process.argv.slice(2)) {
  const res = JSON.parse(fs.readFileSync(file, "utf8"));
  const tally = (only) => {
    let tp = 0, np = 0, nr = 0, ious = [], worst = [];
    for (const r of res.results) {
      const keep = (x) => !only || only.has(x.label);
      const P = r.regions.filter(keep), R = ref[r.page].regions.filter(keep);
      np += P.length; nr += R.length;
      const used = new Set(); let found = 0;
      for (const e of R) {
        let best = -1, bi = 0.5;
        P.forEach((p, i) => { if (!used.has(i) && p.label === e.label && iou(p.bbox, e.bbox) >= bi) { best = i; bi = iou(p.bbox, e.bbox); } });
        if (best >= 0) { used.add(best); tp++; found++; ious.push(bi); }
      }
      worst.push([r.page, R.length - found + (P.length - found)]);
    }
    const p = tp / np, rc = tp / nr;
    return { precision: +p.toFixed(3), recall: +rc.toFixed(3), f1: +(2 * p * rc / (p + rc)).toFixed(3),
             matched_iou: +(ious.reduce((a, b) => a + b, 0) / ious.length).toFixed(4),
             worst: worst.sort((a, b) => b[1] - a[1]).slice(0, 3).filter((w) => w[1] > 0).map((w) => w.join(":")).join(" ") };
  };
  console.log(path.basename(file).replace("layout_browser_", "").replace(".json", ""), "| all", JSON.stringify(tally()), "| text", JSON.stringify(tally(TEXT)));
}
