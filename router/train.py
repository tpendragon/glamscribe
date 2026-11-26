#!/usr/bin/env python3
"""Train the tiny multi-head page-type router.

Usage (from router/):
  .venv/bin/python train.py                         # default: mobilenetv4_conv_small @384
  .venv/bin/python train.py --arch efficientnet_b0 --size 512 --epochs 30
  .venv/bin/python train.py --baseline              # frozen backbone + logistic regression only

Reads data/labels.jsonl (teacher labels), splits by item_id 85/15 (deterministic hash),
fine-tunes an ImageNet-pretrained timm backbone with 5 heads and reports per-head metrics on
the held-out split and on the 40 eval pages (evals/, answer key data/eval_key.json).
Best checkpoint -> weights/<run>.pt ; metrics -> weights/<run>.metrics.json
"""
import argparse
import collections
import glob
import hashlib
import json
import math
import os
import random
import time

import numpy as np
import timm
import torch
import torch.nn as nn
import torch.nn.functional as F
from PIL import Image, ImageFilter
import torchvision.transforms.v2 as T

from label import SCRIPTS, MATERIALS, LAYOUTS, score_eval, load_eval_pages

ROOT = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.join(ROOT, "data")
WEIGHTS = os.path.join(ROOT, "weights")
MEAN = (0.485, 0.456, 0.406)
STD = (0.229, 0.224, 0.225)
PAD_RGB = (255, 255, 255)
HEADS = {"scripts": len(SCRIPTS), "material": len(MATERIALS), "layout": len(LAYOUTS),
         "has_text": 1, "rotated_text": 1}
ARCHS = {
    "mobilenetv4_conv_small": "mobilenetv4_conv_small.e2400_r224_in1k",
    "mobilenetv3_small_100": "mobilenetv3_small_100.lamb_in1k",
    "mobilenetv3_large_100": "mobilenetv3_large_100.ra_in1k",
    "efficientnet_b0": "efficientnet_b0.ra_in1k",
}


# ------------------------------------------------------------------ preprocessing
def letterbox(im, size, pad=PAD_RGB):
    """Exact preprocessing contract (mirrored in model/labels.json):
    RGB; scale so the LONGER side == size (bilinear, aspect preserved, short side = round(s*size/long));
    paste centered on a size x size canvas filled with pad colour (offset = floor((size - w)/2))."""
    im = im.convert("RGB")
    w, h = im.size
    s = size / max(w, h)
    nw, nh = max(1, round(w * s)), max(1, round(h * s))
    im = im.resize((nw, nh), Image.BILINEAR)
    canvas = Image.new("RGB", (size, size), pad)
    canvas.paste(im, ((size - nw) // 2, (size - nh) // 2))
    return canvas


def to_tensor(im):
    a = torch.from_numpy(np.asarray(im, dtype=np.float32) / 255.0).permute(2, 0, 1)
    return T.functional.normalize(a, MEAN, STD)


def load_thumb(path, max_side=512):
    im = Image.open(path).convert("RGB")
    if max(im.size) > max_side:
        im.thumbnail((max_side, max_side), Image.LANCZOS)  # eval images are 2000px; match training thumbnails
    return im


class Aug:
    """Mild augmentation: no flips (text direction matters)."""

    def __init__(self, size):
        self.size = size
        self.jitter = T.ColorJitter(0.3, 0.3, 0.25, 0.03)

    def __call__(self, im):
        w, h = im.size
        if random.random() < 0.7:  # random crop keeping 85-100% of each side
            cw, ch = int(w * random.uniform(0.85, 1.0)), int(h * random.uniform(0.85, 1.0))
            x, y = random.randint(0, w - cw), random.randint(0, h - ch)
            im = im.crop((x, y, x + cw, y + ch))
        if random.random() < 0.5:
            im = im.rotate(random.uniform(-4, 4), resample=Image.BILINEAR, expand=False, fillcolor=PAD_RGB)
        im = self.jitter(im)
        if random.random() < 0.15:
            im = im.convert("L").convert("RGB")
        if random.random() < 0.15:
            im = im.filter(ImageFilter.GaussianBlur(random.uniform(0.3, 1.0)))
        return letterbox(im, self.size)


# ------------------------------------------------------------------ data
def targets(r):
    s = torch.zeros(len(SCRIPTS))
    for x in r["scripts"]:
        s[SCRIPTS.index(x)] = 1
    return {"scripts": s, "material": torch.tensor(MATERIALS.index(r["material"])),
            "layout": torch.tensor(LAYOUTS.index(r["layout"])),
            "has_text": torch.tensor(float(r["has_text"])), "rotated_text": torch.tensor(float(r["rotated_text"]))}


def split_of(item_id, val_frac=0.15):
    h = int(hashlib.sha1(("router-split:" + item_id).encode()).hexdigest()[:8], 16) / 0xFFFFFFFF
    return "val" if h < val_frac else "train"


class DS(torch.utils.data.Dataset):
    def __init__(self, recs, size, train):
        self.recs, self.size, self.train = recs, size, train
        self.imgs = [load_thumb(os.path.join(ROOT, r["image"])) for r in recs]
        self.aug = Aug(size)

    def __len__(self):
        return len(self.recs)

    def __getitem__(self, i):
        im = self.imgs[i]
        im = self.aug(im) if self.train else letterbox(im, self.size)
        return to_tensor(im), targets(self.recs[i])


def load_labels(path=os.path.join(DATA, "labels.jsonl")):
    recs = [json.loads(l) for l in open(path)]
    recs = [r for r in recs if r["material"] in MATERIALS and r["layout"] in LAYOUTS]
    seen = set()
    out = []
    for r in recs:  # dedupe (resumable labeller may have duplicates)
        if r["id"] not in seen:
            seen.add(r["id"])
            out.append(r)
    return out


# ------------------------------------------------------------------ model
class Router(nn.Module):
    def __init__(self, arch, pretrained=True, drop=0.2):
        super().__init__()
        self.backbone = timm.create_model(ARCHS.get(arch, arch), pretrained=pretrained, num_classes=0)
        self.backbone.eval()
        with torch.no_grad():  # feature dim after timm's pre-logits (e.g. 1280 for mnv4 small, not num_features)
            d = self.backbone(torch.zeros(1, 3, 64, 64)).shape[1]
        self.backbone.train()
        self.drop = nn.Dropout(drop)
        self.heads = nn.ModuleDict({k: nn.Linear(d, n) for k, n in HEADS.items()})

    def forward(self, x):
        f = self.drop(self.backbone(x))
        return tuple(self.heads[k](f) for k in HEADS)  # order = HEADS keys (ONNX outputs)


def losses(out, y, cw):
    o = dict(zip(HEADS, out))
    l = {
        "scripts": F.binary_cross_entropy_with_logits(o["scripts"], y["scripts"]),
        "material": F.cross_entropy(o["material"], y["material"], weight=cw["material"], label_smoothing=0.05),
        "layout": F.cross_entropy(o["layout"], y["layout"], weight=cw["layout"], label_smoothing=0.05),
        "has_text": F.binary_cross_entropy_with_logits(o["has_text"][:, 0], y["has_text"]),
        "rotated_text": F.binary_cross_entropy_with_logits(o["rotated_text"][:, 0], y["rotated_text"],
                                                           pos_weight=cw["rotated_pos"]),
    }
    return sum(l.values()), l


def class_weights(recs, dev):
    cw = {}
    for head, classes in (("material", MATERIALS), ("layout", LAYOUTS)):
        c = collections.Counter(r[head] for r in recs)
        w = torch.tensor([1.0 / math.sqrt(max(c[k], 3)) for k in classes])
        cw[head] = (w / w.mean()).to(dev)
    pos = sum(r["rotated_text"] for r in recs)
    cw["rotated_pos"] = torch.tensor(min(5.0, math.sqrt((len(recs) - pos) / max(pos, 1)))).to(dev)
    return cw


# ------------------------------------------------------------------ prediction + metrics
def decode(logits_tuple, thr):
    """logits (numpy) -> list of label dicts, applying the same rules documented in labels.json."""
    o = dict(zip(HEADS, logits_tuple))
    sig = lambda z: 1 / (1 + np.exp(-z))
    sp, ht, rt = sig(o["scripts"]), sig(o["has_text"][:, 0]), sig(o["rotated_text"][:, 0])
    res = []
    for i in range(len(sp)):
        scripts = [SCRIPTS[j] for j in range(len(SCRIPTS)) if sp[i, j] >= thr["scripts"] and SCRIPTS[j] != "none"]
        has_text = bool(ht[i] >= thr["has_text"])
        if not has_text:
            scripts = ["none"]
        elif not scripts:  # has text but no script above threshold: take argmax over real scripts
            j = int(np.argmax(sp[i, :-1]))
            scripts = [SCRIPTS[j]]
        res.append({"scripts": scripts, "material": MATERIALS[int(np.argmax(o["material"][i]))],
                    "layout": LAYOUTS[int(np.argmax(o["layout"][i]))], "has_text": has_text,
                    "rotated_text": bool(rt[i] >= thr["rotated_text"])})
    return res


def f1(tp, fp, fn):
    return 2 * tp / max(1, 2 * tp + fp + fn)


def metrics(preds, recs):
    m = {}
    # scripts
    per = {}
    for s in SCRIPTS:
        tp = sum(s in p["scripts"] and s in r["scripts"] for p, r in zip(preds, recs))
        fp = sum(s in p["scripts"] and s not in r["scripts"] for p, r in zip(preds, recs))
        fn = sum(s not in p["scripts"] and s in r["scripts"] for p, r in zip(preds, recs))
        if tp + fn:
            per[s] = {"f1": round(f1(tp, fp, fn), 3), "support": tp + fn}
    m["scripts_exact"] = np.mean([set(p["scripts"]) == set(r["scripts"]) for p, r in zip(preds, recs)])
    m["scripts_macro_f1"] = np.mean([v["f1"] for v in per.values()])
    m["scripts_per_class"] = per
    for head, classes in (("material", MATERIALS), ("layout", LAYOUTS)):
        m[f"{head}_acc"] = np.mean([p[head] == r[head] for p, r in zip(preds, recs)])
        f1s = []
        conf = collections.Counter()
        for c in classes:
            tp = sum(p[head] == c and r[head] == c for p, r in zip(preds, recs))
            fp = sum(p[head] == c and r[head] != c for p, r in zip(preds, recs))
            fn = sum(p[head] != c and r[head] == c for p, r in zip(preds, recs))
            if tp + fn:
                f1s.append(f1(tp, fp, fn))
        for p, r in zip(preds, recs):
            if p[head] != r[head]:
                conf[f"{r[head]}->{p[head]}"] += 1
        m[f"{head}_macro_f1"] = np.mean(f1s)
        m[f"{head}_confusions"] = dict(conf.most_common(8))
    for head in ("has_text", "rotated_text"):
        tp = sum(p[head] and r[head] for p, r in zip(preds, recs))
        fp = sum(p[head] and not r[head] for p, r in zip(preds, recs))
        fn = sum(not p[head] and r[head] for p, r in zip(preds, recs))
        m[f"{head}_acc"] = np.mean([p[head] == r[head] for p, r in zip(preds, recs)])
        m[f"{head}_f1"] = f1(tp, fp, fn)
        m[f"{head}_support"] = tp + fn
    return {k: (round(float(v), 4) if isinstance(v, (float, np.floating)) else v) for k, v in m.items()}


def summary_line(m):
    return ("scripts exact %.3f macroF1 %.3f | material acc %.3f mF1 %.3f | layout acc %.3f mF1 %.3f | "
            "has_text acc %.3f | rotated F1 %.3f (n=%d)") % (
        m["scripts_exact"], m["scripts_macro_f1"], m["material_acc"], m["material_macro_f1"],
        m["layout_acc"], m["layout_macro_f1"], m["has_text_acc"], m["rotated_text_f1"], m["rotated_text_support"])


@torch.no_grad()
def predict_logits(model, tensors, dev, bs=64):
    model.eval()
    outs = [[] for _ in HEADS]
    for i in range(0, len(tensors), bs):
        x = torch.stack(tensors[i:i + bs]).to(dev)
        for k, o in enumerate(model(x)):
            outs[k].append(o.float().cpu().numpy())
    return tuple(np.concatenate(o) for o in outs)


def eval_pages_tensors(size):
    pages = load_eval_pages()
    return pages, [to_tensor(letterbox(load_thumb(p["path"]), size)) for p in pages]


# ------------------------------------------------------------------ baseline
@torch.no_grad()
def baseline(arch, size, train_recs, val_recs, dev):
    from sklearn.linear_model import LogisticRegression
    bb = timm.create_model(ARCHS.get(arch, arch), pretrained=True, num_classes=0).to(dev).eval()

    def feats(tensors):
        out = []
        for i in range(0, len(tensors), 64):
            out.append(bb(torch.stack(tensors[i:i + 64]).to(dev)).cpu().numpy())
        return np.concatenate(out)

    tr = DS(train_recs, size, False)
    va = DS(val_recs, size, False)
    Xtr = feats([tr[i][0] for i in range(len(tr))])
    Xva = feats([va[i][0] for i in range(len(va))])
    pages, ept = eval_pages_tensors(size)
    Xev = feats(ept)
    mu, sd = Xtr.mean(0), Xtr.std(0) + 1e-6
    Xtr, Xva, Xev = (Xtr - mu) / sd, (Xva - mu) / sd, (Xev - mu) / sd

    def fit_predict(y, binary):
        if len(set(y)) < 2:
            const = y[0]
            return lambda X: np.full((len(X),), 8.0 if const else -8.0) if binary else None
        clf = LogisticRegression(C=0.05, max_iter=3000, class_weight="balanced" if not binary else None)
        clf.fit(Xtr, y)
        if binary:
            return lambda X: clf.decision_function(X)
        def f(X, classes_n):
            lp = np.full((len(X), classes_n), -1e9)
            lp[:, clf.classes_] = clf.predict_log_proba(X)
            return lp
        return f

    outs_va, outs_ev = [], []
    sc = [fit_predict(np.array([s in r["scripts"] for r in train_recs]), True) for s in SCRIPTS]
    outs_va.append(np.stack([f(Xva) for f in sc], 1)); outs_ev.append(np.stack([f(Xev) for f in sc], 1))
    for head, classes in (("material", MATERIALS), ("layout", LAYOUTS)):
        f = fit_predict(np.array([classes.index(r[head]) for r in train_recs]), False)
        outs_va.append(f(Xva, len(classes))); outs_ev.append(f(Xev, len(classes)))
    for head in ("has_text", "rotated_text"):
        f = fit_predict(np.array([bool(r[head]) for r in train_recs]), True)
        outs_va.append(f(Xva)[:, None]); outs_ev.append(f(Xev)[:, None])
    thr = {"scripts": 0.5, "has_text": 0.5, "rotated_text": 0.5}
    mv = metrics(decode(tuple(outs_va), thr), val_recs)
    print("BASELINE held-out:", summary_line(mv))
    print("BASELINE eval pages:")
    ev = score_eval({p["id"]: d for p, d in zip(pages, decode(tuple(outs_ev), thr))})
    return {"heldout": mv, "eval_pages": ev}


# ------------------------------------------------------------------ main
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", default="mobilenetv4_conv_small")
    ap.add_argument("--size", type=int, default=384)
    ap.add_argument("--epochs", type=int, default=25)
    ap.add_argument("--bs", type=int, default=32)
    ap.add_argument("--lr", type=float, default=1e-3)
    ap.add_argument("--wd", type=float, default=0.02)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--baseline", action="store_true", help="only run the frozen-backbone + logreg baseline")
    ap.add_argument("--no-baseline", action="store_true")
    ap.add_argument("--all-data", action="store_true", help="train on train+val (final model; val metrics then optimistic)")
    ap.add_argument("--name", default=None)
    ap.add_argument("--labels", default=os.path.join(DATA, "labels.jsonl"))
    a = ap.parse_args()

    random.seed(a.seed); np.random.seed(a.seed); torch.manual_seed(a.seed)
    dev = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    recs = load_labels(a.labels)
    train_recs = [r for r in recs if split_of(r["item_id"]) == "train"]
    val_recs = [r for r in recs if split_of(r["item_id"]) == "val"]
    if a.all_data:
        train_recs = recs
    print(f"{len(recs)} labelled pages: {len(train_recs)} train / {len(val_recs)} val "
          f"({len({r['item_id'] for r in val_recs})} val items) on {dev}")
    name = a.name or f"{a.arch}_{a.size}" + ("_all" if a.all_data else "")
    os.makedirs(WEIGHTS, exist_ok=True)
    result = {"arch": a.arch, "size": a.size, "args": vars(a)}

    if not a.no_baseline:
        result["baseline"] = baseline(a.arch, a.size, train_recs, val_recs, dev)
        if a.baseline:
            json.dump(result, open(os.path.join(WEIGHTS, f"baseline_{a.arch}_{a.size}.metrics.json"), "w"), indent=1)
            return

    model = Router(a.arch).to(dev)
    nparams = sum(p.numel() for p in model.parameters())
    print(f"model {a.arch}: {nparams/1e6:.2f}M params")
    tr = torch.utils.data.DataLoader(DS(train_recs, a.size, True), batch_size=a.bs, shuffle=True,
                                     num_workers=4, persistent_workers=True, drop_last=True)
    va_ds = DS(val_recs, a.size, False)
    va_t = [va_ds[i][0] for i in range(len(va_ds))]
    pages, ev_t = eval_pages_tensors(a.size)
    cw = class_weights(train_recs, dev)
    bb_params = list(model.backbone.parameters())
    hd_params = [p for n, p in model.named_parameters() if not n.startswith("backbone.")]
    opt = torch.optim.AdamW([{"params": bb_params, "lr": a.lr * 0.5}, {"params": hd_params, "lr": a.lr}],
                            weight_decay=a.wd)
    steps = a.epochs * len(tr)
    warm = len(tr)
    sched = torch.optim.lr_scheduler.LambdaLR(
        opt, lambda s: min(1.0, (s + 1) / warm) * 0.5 * (1 + math.cos(math.pi * min(1.0, s / steps))))
    thr = {"scripts": 0.5, "has_text": 0.5, "rotated_text": 0.5}
    best, best_score = None, -1
    for ep in range(a.epochs):
        model.train()
        t0 = time.time()
        tot = 0.0
        for x, y in tr:
            x = x.to(dev)
            y = {k: v.to(dev) for k, v in y.items()}
            loss, _ = losses(model(x), y, cw)
            opt.zero_grad()
            loss.backward()
            opt.step()
            sched.step()
            tot += loss.item()
        mv = metrics(decode(predict_logits(model, va_t, dev), thr), val_recs)
        score = mv["scripts_exact"] + mv["material_acc"] + mv["layout_acc"] + 0.5 * mv["material_macro_f1"]
        print(f"ep {ep+1:2d} loss {tot/len(tr):.3f} {time.time()-t0:.0f}s | {summary_line(mv)}", flush=True)
        if a.all_data or score > best_score:
            best_score = score
            best = {k: v.detach().cpu().clone() for k, v in model.state_dict().items()}
            best_ep = ep + 1
    model.load_state_dict(best)
    mv = metrics(decode(predict_logits(model, va_t, dev), thr), val_recs)
    print(f"\nBEST (epoch {best_ep}) held-out: {summary_line(mv)}")
    print(json.dumps({k: v for k, v in mv.items() if "conf" in k or "per_class" in k}, indent=1))
    print("eval pages:")
    ev_pred = decode(predict_logits(model, ev_t, dev), thr)
    ev = score_eval({p["id"]: d for p, d in zip(pages, ev_pred)})
    result.update({"params": nparams, "best_epoch": best_ep, "heldout": mv, "eval_pages": ev,
                   "eval_preds": {p["id"]: d for p, d in zip(pages, ev_pred)}, "thresholds": thr})
    torch.save({"state_dict": best, "arch": a.arch, "size": a.size, "thresholds": thr,
                "mean": MEAN, "std": STD, "pad_rgb": PAD_RGB}, os.path.join(WEIGHTS, f"{name}.pt"))
    json.dump(result, open(os.path.join(WEIGHTS, f"{name}.metrics.json"), "w"), indent=1, default=float)
    print(f"saved weights/{name}.pt")


if __name__ == "__main__":
    main()
