// node compare_router.mjs results/router_browser_*.json -> agreement vs Elixir
import fs from "node:fs";
const ex = Object.fromEntries(JSON.parse(fs.readFileSync("results/router_elixir.json", "utf8")).map((r) => [r.page, r]));
const flat = (p) => Object.entries(p).flatMap(([k, v]) => typeof v === "number" ? [[k, v]] : Object.entries(v).map(([c, x]) => [`${k}.${c}`, x]));
const median = (a) => { const s = [...a].sort((x, y) => x - y); return s[Math.floor(s.length / 2)]; };
for (const f of process.argv.slice(2)) {
  const run = JSON.parse(fs.readFileSync(f, "utf8"));
  const rs = run.results.slice(1); // drop first page (warm-up) from timing
  let agree = { scripts: 0, material: 0, layout: 0, has_text: 0, rotate: 0, all: 0 };
  let maxd = 0, sumd = 0, nd = 0, worst = "";
  const diffs = [];
  for (const r of run.results) {
    const e = ex[r.page];
    const same = {
      scripts: JSON.stringify(r.scripts) === JSON.stringify(e.scripts), material: r.material === e.material,
      layout: r.layout === e.layout, has_text: r.has_text === e.has_text, rotate: r.rotate === e.rotate,
    };
    for (const k in same) agree[k] += same[k];
    if (Object.values(same).every(Boolean)) agree.all++;
    else diffs.push(`${r.page}: ` + Object.keys(same).filter((k) => !same[k]).map((k) => `${k} ${JSON.stringify(e[k])}->${JSON.stringify(r[k])}`).join("; "));
    const ef = Object.fromEntries(flat(e.probs));
    for (const [k, v] of flat(r.probs)) { const d = Math.abs(v - ef[k]); sumd += d; nd++; if (d > maxd) { maxd = d; worst = `${r.page} ${k}`; } }
  }
  const n = run.results.length;
  console.log(`\n## ${f}  (n=${n}, load ${run.load_ms.toFixed(0)} ms)`);
  console.log(Object.entries(agree).map(([k, v]) => `${k} ${v}/${n}`).join(", "));
  console.log(`prob |diff|: mean ${(sumd / nd).toFixed(4)}, max ${maxd.toFixed(3)} (${worst})`);
  console.log(`ms/page (excl. first): median total ${median(rs.map((r) => r.elapsed_ms)).toFixed(1)}, preprocess ${median(rs.map((r) => r.preprocess_ms)).toFixed(1)}, infer ${median(rs.map((r) => r.infer_ms)).toFixed(1)}; first page ${run.results[0].elapsed_ms.toFixed(0)}`);
  diffs.forEach((d) => console.log("  diff " + d));
}
