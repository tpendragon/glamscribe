"""Summarize eval_out/*.jsonl into a category x pipeline table (markdown)."""
import collections, glob, json, os, sys
out = sys.argv[1] if len(sys.argv) > 1 else "eval_out"
rows = [json.loads(l) for f in sorted(glob.glob(f"{out}/*.jsonl")) for l in open(f)]
# Score only pages every pipeline saw (the eval set grew while runs were in progress).
common = set.intersection(*[{r["id"] for r in rows if r["model"] == m} for m in {r["model"] for r in rows}])
rows = [r for r in rows if r["id"] in common]
print(f"{len(common)} pages\n")
models = sorted({r["model"] for r in rows}, key=["mineru-vlm", "docling-standard", "docling-granite"].index)
cats = sorted({r["id"].split("__")[0] for r in rows})
agg = collections.defaultdict(list)
for r in rows:
    agg[(r["id"].split("__")[0], r["model"])].append(r)
    agg[("ALL", r["model"])].append(r)
print("| category | " + " | ".join(f"{m} CER / s" for m in models) + " |")
print("|---|" + "---|" * len(models))
for c in cats + ["ALL"]:
    cells = []
    for m in models:
        rs = agg[(c, m)]
        if not rs:
            cells.append("-"); continue
        cer = sum(min(r["cer"], 9.99) for r in rs) / len(rs)
        s = sum(r["seconds"] for r in rs) / len(rs)
        cells.append(f"{cer:.3f} / {s:.1f}")
    print(f"| {c} | " + " | ".join(cells) + " |")
print()
print("| category | " + " | ".join(f"{m} bow_f1" for m in models) + " |")
print("|---|" + "---|" * len(models))
for c in cats + ["ALL"]:
    cells = []
    for m in models:
        rs = [r for r in agg[(c, m)] if r["bow_f1"] is not None]
        cells.append(f"{sum(r['bow_f1'] for r in rs)/len(rs):.3f}" if rs else "-")
    print(f"| {c} | " + " | ".join(cells) + " |")
