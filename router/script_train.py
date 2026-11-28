#!/usr/bin/env python3
"""Train the crop-level script + orientation classifier (see SCRIPT_MODEL.md).

Data: data/script/{pages,teacher,layout}.jsonl from script_sample.py and
script_prep.py. Each sample is a random window (180-480 px at the page's
1600 px scale, resized to 224) taken from a PP-DocLayoutV3 text region of a
page whose catalogue script the teacher confirmed, or a "none" window from
outside all regions / an image region / a page with no text. Windows are
rotated by a random multiple of 90 degrees for the orientation head.

  .venv/bin/python script_train.py --arch mobilenetv4_conv_small --epochs 12 --name scr_mnv4s
"""
import argparse
import collections
import json
import math
import os
import random
import sys
import time

import numpy as np
import timm
import torch
import torch.nn as nn
import torch.nn.functional as F
from PIL import Image, ImageFilter

ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, ROOT)
from script_infer import CLASSES, NONE, WIN, predict  # noqa: E402

DATA = os.path.join(ROOT, "data", "script")
IMAGES = os.path.join(DATA, "images")
REPO = os.path.dirname(ROOT)
TEXT_LABELS = {"text", "title", "heading", "vertical_text", "toc", "table", "caption", "footnote",
               "reference", "aside_text", "algorithm"}
# teacher scripts accepted for each catalogue class (anything else -> page dropped)
ACCEPT = {"kana": [{"han", "kana"}, {"kana"}], "han": [{"han"}],
          # the 2B teacher adds Devanagari to Nastaliq/Naskh pages (Pashto, Sindhi,
          # Saraiki) and Cyrillic to Greek capitals; checked by eye, both are
          # single-script pages
          "arabic": [{"arabic"}, {"arabic", "devanagari"}],
          "greek": [{"greek"}, {"greek", "cyrillic"}]}
# a Punjabi page the teacher reads as Arabic script is Shahmukhi: keep it as arabic
RELABEL = {("gurmukhi", frozenset({"arabic"})): "arabic",
           # Korean items in hanja (classical Chinese) are Han script on the page
           ("hangul", frozenset({"han"})): "han"}
MEAN = torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1)
STD = torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1)


def jl(name):
    path = os.path.join(DATA, name)
    return {r["id"]: r for r in map(json.loads, open(path))} if os.path.exists(path) else {}


def build_pages(use_teacher=True):
    pages, teacher, layout = jl("pages.jsonl"), jl("teacher.jsonl"), jl("layout.jsonl")
    out, why = [], collections.Counter()
    for pid, p in pages.items():
        lay = layout.get(pid)
        t = teacher.get(pid) if use_teacher else {"has_text": True, "scripts": [p["label"]]}
        if p["label"] == "kana" and not use_teacher:
            t = {"has_text": True, "scripts": ["han", "kana"]}
        if not t or not lay:
            why["unprocessed"] += 1
            continue
        ts = frozenset(t["scripts"])
        cls = p["label"]
        if not t["has_text"] or ts == {"none"}:
            label = "none"
        elif cls == "greek" and "Greek, Ancient (to 1453)" in p["languages"]:
            # Figgy's ancient Greek items are mostly papyri in Greek cursive, which
            # the 2B teacher reads as latin/arabic/hebrew: it confirms there is
            # text, and the catalogue gives the script
            label = "greek"
        elif (cls, ts) in RELABEL:
            label = RELABEL[(cls, ts)]
        elif ts in [frozenset(a) for a in ACCEPT.get(cls, [{cls}])]:
            label = cls
        else:
            why[f"teacher disagrees ({cls})"] += 1
            continue
        W, H = lay["w"], lay["h"]
        text = [r["bbox"] for r in lay["regions"] if r["label"] in TEXT_LABELS]
        other = [r["bbox"] for r in lay["regions"] if r["label"] not in TEXT_LABELS]
        if label != "none" and not text:  # layout found nothing (faint manuscripts): central area
            text = [[W * 0.1, H * 0.1, W * 0.9, H * 0.9]]
        out.append({"id": pid, "item": p["item_id"], "split": p["split"], "label": label,
                    "w": W, "h": H, "text": text, "other": other,
                    "images": [r["bbox"] for r in lay["regions"] if r["label"] == "image"]})
        why[f"kept {label}"] += 1
    return out, why


def overlap(win, boxes):
    x0, y0, x1, y1 = win
    a = 0.0
    for b in boxes:
        ix = max(0, min(x1, b[2]) - max(x0, b[0]))
        iy = max(0, min(y1, b[3]) - max(y0, b[1]))
        a += ix * iy
    return a / ((x1 - x0) * (y1 - y0))


class Crops(torch.utils.data.Dataset):
    """Each index draws a fresh random window; `fixed` seeds it for validation."""

    def __init__(self, pages, n, none_frac=0.15, fixed=False, augment=True):
        self.pages, self.n, self.fixed, self.augment = pages, n, fixed, augment
        by = collections.defaultdict(list)
        for i, p in enumerate(pages):
            by[p["label"]].append(i)
        self.by = {k: v for k, v in by.items() if k != "none"}
        self.all = list(range(len(pages)))
        self.none_frac = none_frac

    def __len__(self):
        return self.n

    def window(self, rng, p, box):
        s = math.exp(rng.uniform(math.log(180), math.log(480)))
        s = min(s, p["w"], p["h"])
        cx, cy = rng.uniform(box[0], box[2]), rng.uniform(box[1], box[3])
        x0 = min(max(0, cx - s / 2), p["w"] - s)
        y0 = min(max(0, cy - s / 2), p["h"] - s)
        return [x0, y0, x0 + s, y0 + s]

    def draw(self, rng):
        if rng.random() < self.none_frac:
            p = self.pages[rng.choice(self.all)]
            if p["label"] == "none":
                return p, self.window(rng, p, [0, 0, p["w"], p["h"]]), NONE
            if p["images"] and rng.random() < 0.4:
                return p, self.window(rng, p, rng.choice(p["images"])), NONE
            for _ in range(12):
                w = self.window(rng, p, [0, 0, p["w"], p["h"]])
                if overlap(w, p["text"]) < 0.03:
                    return p, w, NONE
            return self.draw(rng)
        cls = rng.choice(sorted(self.by))  # class-balanced
        p = self.pages[rng.choice(self.by[cls])]
        areas = [(b[2] - b[0]) * (b[3] - b[1]) for b in p["text"]]
        box = rng.choices(p["text"], weights=[math.sqrt(a) for a in areas])[0]
        return p, self.window(rng, p, box), CLASSES.index(cls)

    def __getitem__(self, i):
        rng = random.Random(i) if self.fixed else random.Random()
        p, w, y = self.draw(rng)
        im = Image.open(os.path.join(IMAGES, p["id"] + ".jpg")).convert("RGB")
        im = im.crop(tuple(round(v) for v in w)).resize((WIN, WIN), Image.BILINEAR)
        k = rng.randrange(4)
        if self.augment:
            if rng.random() < 0.3:
                im = im.convert("L").convert("RGB")
            if rng.random() < 0.2:
                im = im.filter(ImageFilter.GaussianBlur(rng.uniform(0.3, 1.2)))
        im = im.rotate(-90 * k)  # image rotated k*90 degrees clockwise
        x = torch.from_numpy(np.asarray(im).copy()).permute(2, 0, 1)
        if self.augment:
            x = x.float() * rng.uniform(0.75, 1.25) + rng.uniform(-25, 25)
            x = x.clamp(0, 255).to(torch.uint8)
        return x, y, (k if y != NONE else -100)


class CropNet(nn.Module):
    """uint8 NHWC in, (script probs, orientation probs) out — the ONNX contract."""

    def __init__(self, arch, pretrained=True):
        super().__init__()
        self.body = timm.create_model(arch, pretrained=pretrained, num_classes=0)
        with torch.no_grad():  # pooled width (mnv4's conv head makes it != num_features)
            d = self.body.eval()(torch.zeros(1, 3, WIN, WIN)).shape[-1]
        self.body.train()
        self.script = nn.Linear(d, len(CLASSES))
        self.orient = nn.Linear(d, 4)

    def logits(self, x):  # x: float NCHW normalised
        f = self.body(x)
        return self.script(f), self.orient(f)

    def forward(self, x_u8_nhwc):
        x = x_u8_nhwc.permute(0, 3, 1, 2).float() / 255.0
        x = (x - MEAN.to(x.device)) / STD.to(x.device)
        s, o = self.logits(x)
        return s.softmax(-1), o.softmax(-1)


def norm(xb, dev):
    x = xb.to(dev).float() / 255.0
    return (x - MEAN.to(dev)) / STD.to(dev)


def evaluate_crops(model, loader, dev):
    model.eval()
    hit = tot = ohit = otot = 0
    conf = collections.Counter()
    with torch.no_grad():
        for xb, yb, kb in loader:
            s, o = model.logits(norm(xb, dev))
            ps, po = s.argmax(-1).cpu(), o.argmax(-1).cpu()
            hit += (ps == yb).sum().item()
            tot += len(yb)
            m = kb >= 0
            ohit += (po[m] == kb[m]).sum().item()
            otot += m.sum().item()
            for a, b in zip(yb.tolist(), ps.tolist()):
                if a != b:
                    conf[(CLASSES[a], CLASSES[b])] += 1
    return hit / tot, ohit / max(otot, 1), conf.most_common(8)


def eval_pages(model, dev, verbose=False, **kw):
    """Page-level script accuracy on the router answer key + the Chinese table pages."""
    key = {k: v for k, v in json.load(open(os.path.join(ROOT, "data", "eval_key.json"))).items()
           if not k.startswith("_")}
    for f in sorted(os.listdir(os.path.join(REPO, "evals", "images"))):
        if f.startswith("table_zh__"):
            key.setdefault(f[:-4], {"scripts": ["han"]})
    model.eval()

    def run(batch):
        with torch.no_grad():
            s, o = model(torch.from_numpy(batch).to(dev))
        return s.cpu().numpy(), o.cpu().numpy()

    hits, rows = 0, []
    for pid, k in key.items():
        img = Image.open(os.path.join(REPO, "evals", "images", pid + ".jpg"))
        r = predict(img, run, **kw)
        opt = set(k.get("scripts_opt", []))
        ok = set(r["router_scripts"]) - {"other"} - opt == set(k["scripts"]) - opt
        hits += ok
        rows.append((pid, ok, r["router_scripts"], k["scripts"], r["shares"], r["orientation"]))
        if verbose and not ok:
            print(f"  MISS {pid:32} pred={r['router_scripts']} key={k['scripts']} {r['shares']}")
    base = sum(ok for pid, ok, *_ in rows if not pid.startswith("table_zh__") or pid.endswith("_005"))
    return hits, len(rows), base, rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", default="mobilenetv4_conv_small")
    ap.add_argument("--epochs", type=int, default=12)
    ap.add_argument("--per-epoch", type=int, default=24000)
    ap.add_argument("--bs", type=int, default=96)
    ap.add_argument("--lr", type=float, default=1e-3)
    ap.add_argument("--workers", type=int, default=8)
    ap.add_argument("--name", default="scr")
    ap.add_argument("--no-teacher", action="store_true", help="catalogue labels only (pipeline check)")
    a = ap.parse_args()

    pages, why = build_pages(not a.no_teacher)
    print(dict(why))
    train = [p for p in pages if p["split"] == "train"]
    val = [p for p in pages if p["split"] == "val"]
    print(f"pages: train {len(train)}, val {len(val)}; "
          f"train labels {collections.Counter(p['label'] for p in train)}")
    dev = "mps" if torch.backends.mps.is_available() else "cpu"
    model = CropNet(a.arch).to(dev)
    print(f"{a.arch}: {sum(p.numel() for p in model.parameters()) / 1e6:.2f}M params")
    tl = torch.utils.data.DataLoader(Crops(train, a.per_epoch), batch_size=a.bs, num_workers=a.workers,
                                     persistent_workers=True)
    vl = torch.utils.data.DataLoader(Crops(val, 3000, fixed=True, augment=False), batch_size=a.bs,
                                     num_workers=a.workers)
    opt = torch.optim.AdamW(model.parameters(), lr=a.lr, weight_decay=0.02)
    steps = a.epochs * len(tl)
    sched = torch.optim.lr_scheduler.OneCycleLR(opt, max_lr=a.lr, total_steps=steps, pct_start=0.1)
    os.makedirs(os.path.join(ROOT, "weights"), exist_ok=True)
    best = -1
    for ep in range(a.epochs):
        model.train()
        t0, tot = time.time(), 0.0
        for xb, yb, kb in tl:
            s, o = model.logits(norm(xb, dev))
            loss = F.cross_entropy(s, yb.to(dev), label_smoothing=0.05) + \
                0.5 * F.cross_entropy(o, kb.to(dev), ignore_index=-100)
            opt.zero_grad()
            loss.backward()
            opt.step()
            sched.step()
            tot += loss.item()
        acc, oacc, conf = evaluate_crops(model, vl, dev)
        hits, n, base, _ = eval_pages(model, dev)
        print(f"ep {ep + 1}: loss {tot / len(tl):.3f}  val crop script {acc:.3f} orient {oacc:.3f}  "
              f"eval pages {hits}/{n} (40-key {base}/40)  {time.time() - t0:.0f}s  confusions {conf[:4]}",
              flush=True)
        score = acc  # select on held-out items only; the eval pages are the test set
        if score > best:
            best = score
            torch.save({"arch": a.arch, "state": model.state_dict()},
                       os.path.join(ROOT, "weights", a.name + ".pt"))
    ck = torch.load(os.path.join(ROOT, "weights", a.name + ".pt"))
    model.load_state_dict(ck["state"])
    hits, n, base, _ = eval_pages(model, dev, verbose=True)
    print(f"best checkpoint: eval pages {hits}/{n} (40-key {base}/40)")


if __name__ == "__main__":
    main()
