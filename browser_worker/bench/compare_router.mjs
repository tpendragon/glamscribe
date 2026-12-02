// node browser_worker/bench/compare_router.mjs browser_worker/results/router_browser_*.json -> raw-output agreement vs Elixir
// The browser only runs the model; decisions are made from these outputs by the
// coordinator (GlamScribe.RawClassification), so matching probabilities means
// matching decisions.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// browser_worker/results/<f>, whatever the working directory
const results = (f) => path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "results", f);
const spec = JSON.parse(fs.readFileSync(results("../../router/model/labels.json"), "utf8"));
const ex = Object.fromEntries(JSON.parse(fs.readFileSync(results("router_elixir.json"), "utf8")).map((r) => [r.page, r]));
const median = (a) => { const s = [...a].sort((x, y) => x - y); return s[Math.floor(s.length / 2)]; };
// Elixir probs are {head: {class: p}} or {head: p}; the browser sends {head: [p...]}
const elixirVec = (probs, o) =>
  o.type === "binary" ? [probs[o.name]] : o.classes.map((c) => probs[o.name][String(c)]);
for (const f of process.argv.slice(2)) {
  const run = JSON.parse(fs.readFileSync(f, "utf8"));
  const rs = run.results.slice(1); // drop first page (warm-up) from timing
  let maxd = 0, sumd = 0, nd = 0, worst = "";
  for (const r of run.results) {
    const e = ex[r.page];
    for (const o of spec.outputs) {
      const ev = elixirVec(e.probs, o);
      r.heads[o.name].forEach((v, i) => {
        const d = Math.abs(v - ev[i]); sumd += d; nd++;
        if (d > maxd) { maxd = d; worst = `${r.page} ${o.name}[${i}]`; }
      });
    }
  }
  const n = run.results.length;
  console.log(`\n## ${f}  (n=${n}, load ${run.load_ms.toFixed(0)} ms)`);
  console.log(`prob |diff| vs Elixir: mean ${(sumd / nd).toFixed(4)}, max ${maxd.toFixed(3)} (${worst})`);
  console.log(`ms/page (excl. first): median total ${median(rs.map((r) => r.elapsed_ms)).toFixed(1)}, preprocess ${median(rs.map((r) => r.preprocess_ms)).toFixed(1)}, infer ${median(rs.map((r) => r.infer_ms)).toFixed(1)}; first page ${run.results[0].elapsed_ms.toFixed(0)}`);
}
