"""Nemotron 3.5 Parse -> ONNX (three graphs) for onnxruntime-web, by hand.

There is no optimum/transformers.js support for `RadioMBartPrefixForCausalLM`,
but the model is small and plain (see mlx_vlm/models/nemotron_parse_v3_5):

  vision   C-RADIOv4-SO400M ViT (27 blocks, 1152 wide, 16 heads, patch 16) on
           NaViT-packed patches of the page at up to 2048x1664 (HxW), with a
           learned 128x128 position grid resampled to the page's content size;
           neck: 1x1 conv to 1024, a (1,4) conv that merges 4 patches along a
           row, plus one summary token  -> rows*cols/4 + 1 prefix embeddings.
  decoder  10-layer mBART decoder used as a causal prefix LM (no cross
           attention, no position embeddings), GQA 16 q / 8 kv heads, tied
           embeddings, vocab 72512.

Graphs (fp32, then q4 = MatMulNBits block 32 asymmetric like our other builds):
  vision_encoder.onnx  patches[N,768], pos_wy[R,128], pos_wx[C,128] -> image_embeds[1,N/4+1,1024]
                       (pos_wy/pos_wx: the resize+sample matrices of the position
                       grid, computed by the caller; N = R*C, C % 4 == 0)
  embed_tokens.onnx    input_ids[1,T] -> inputs_embeds[1,T,1024] (scaled by 32)
  decoder_model_merged.onnx  inputs_embeds[1,T,1024], attention_bias[T,S], past_key_values.{i}.key/value[1,8,P,64]
                       -> logits[1,1,72512] (last position only), present.{i}.key/value

Vision attention is split per head (static loop) so no [16,N,N] score tensor is
ever materialized: at 11.5k vision tokens that would be 8.5 GB per layer.
The decoder takes its causal mask as an input (attention_bias [T,S]) so the
graph has no shape-dependent mask ops (they run on the CPU in onnxruntime-web).

Weights come from the local MLX bf16 conversion (geoHeil/Nemotron-3.5-Parse-MLX-bf16,
the build we serve natively), so this needs no download.

    model_server/.venv/bin/python browser_worker/nemotron_export.py OUT_DIR [--check IMAGE]
"""
import glob
import json
import math
import os
import shutil
import sys

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from safetensors.torch import load_file

SNAP = glob.glob(os.path.expanduser(
    "~/.cache/huggingface/hub/models--geoHeil--Nemotron-3.5-Parse-MLX-bf16/snapshots/*/"))[0]
PROMPT = "</s><s><predict_bbox><predict_classes><output_markdown><predict_text_in_pic>"
MEAN = np.array([0.48145466, 0.4578275, 0.40821073], np.float32)
STD = np.array([0.26862954, 0.26130258, 0.27577711], np.float32)
HEAD_SPLIT = os.environ.get("HEAD_SPLIT", "1") == "1"


def attend(q, k, v, scale):
    """Vision attention, q/k/v [1,H,N,D]. Per head when HEAD_SPLIT, to cap memory."""
    def one(q, k, v):
        return torch.matmul(torch.softmax(torch.matmul(q, k.transpose(-1, -2)) * scale, -1), v)
    if not HEAD_SPLIT:
        return one(q, k, v)
    return torch.cat([one(q[:, h:h + 1], k[:, h:h + 1], v[:, h:h + 1]) for h in range(q.shape[1])], 1)


class VBlock(nn.Module):
    def __init__(s):
        super().__init__()
        s.norm1, s.norm2 = nn.LayerNorm(1152, eps=1e-6), nn.LayerNorm(1152, eps=1e-6)
        s.qkv, s.proj = nn.Linear(1152, 3456), nn.Linear(1152, 1152)
        s.fc1, s.fc2 = nn.Linear(1152, 4304), nn.Linear(4304, 1152)

    def forward(s, x):
        n = x.shape[1]
        qkv = s.qkv(s.norm1(x)).reshape(1, n, 3, 16, 72).permute(2, 0, 3, 1, 4)
        o = attend(qkv[0], qkv[1], qkv[2], 72 ** -0.5)
        x = x + s.proj(o.transpose(1, 2).reshape(1, n, 1152))
        return x + s.fc2(F.gelu(s.fc1(s.norm2(x))))


class Vision(nn.Module):
    def __init__(s):
        super().__init__()
        s.patch_embed = nn.Linear(768, 1152, bias=False)
        s.pos_grid = nn.Parameter(torch.zeros(128, 128, 1152))
        s.cls_token = nn.Parameter(torch.zeros(10, 1152))
        s.blocks = nn.ModuleList([VBlock() for _ in range(27)])
        s.conv1 = nn.Linear(1152, 1024)
        s.ln1, s.ln2, s.ln3 = (nn.LayerNorm(1024, eps=1e-6) for _ in range(3))
        s.conv2 = nn.Linear(4 * 1024, 1024, bias=False)  # (1,4) stride-4 conv as a matmul
        s.sum_proj = nn.Linear(2304, 1024)

    def forward(s, patches, pos_wy, pos_wx):
        r, c = pos_wy.shape[0], pos_wx.shape[0]
        pos = torch.matmul(pos_wy, s.pos_grid.reshape(128, 128 * 1152)).reshape(r, 128, 1152)
        pos = torch.matmul(pos_wx, pos)  # [r, c, 1152]  (pos_wx [c,128] @ [r,128,1152])
        x = s.patch_embed(patches) + pos.reshape(-1, 1152)
        x = torch.cat([s.cls_token, x], 0).unsqueeze(0)
        for b in s.blocks:
            x = b(x)
        summary = x[:, 0:2].reshape(1, 2304)
        f = s.ln1(s.conv1(x[:, 10:]))
        f = s.ln2(s.conv2(f.reshape(1, r * c // 4, 4 * 1024)))
        return torch.cat([f, s.ln3(s.sum_proj(summary)).unsqueeze(1)], 1)


class DLayer(nn.Module):
    def __init__(s):
        super().__init__()
        s.q_proj, s.out_proj = nn.Linear(1024, 1024), nn.Linear(1024, 1024)
        s.k_proj, s.v_proj = nn.Linear(1024, 512), nn.Linear(1024, 512)
        s.self_attn_layer_norm, s.final_layer_norm = nn.LayerNorm(1024), nn.LayerNorm(1024)
        s.fc1, s.fc2 = nn.Linear(1024, 4096), nn.Linear(4096, 1024)

    def forward(s, x, pk, pv, bias):
        # bias [T,S]: additive causal mask from the caller (0 / -inf); a 1xS row of zeros when decoding.
        t = x.shape[1]
        h = s.self_attn_layer_norm(x)
        # GQA without repeating k/v: q heads 2g, 2g+1 share kv head g -> [1,8,2T,64]
        q = s.q_proj(h).reshape(1, t, 8, 2, 64).permute(0, 2, 3, 1, 4).reshape(1, 8, 2 * t, 64)
        k = torch.cat([pk, s.k_proj(h).reshape(1, t, 8, 64).transpose(1, 2)], 2)
        v = torch.cat([pv, s.v_proj(h).reshape(1, t, 8, 64).transpose(1, 2)], 2)
        sc = torch.matmul(q, k.transpose(-1, -2)) * 0.125
        sc = sc.reshape(1, 8, 2, t, -1) + bias
        o = torch.matmul(torch.softmax(sc, -1).reshape(1, 8, 2 * t, -1), v)  # [1,8,2T,64]
        o = o.reshape(1, 8, 2, t, 64).permute(0, 3, 1, 2, 4).reshape(1, t, 1024)
        x = x + s.out_proj(o)
        return x + s.fc2(F.gelu(s.fc1(s.final_layer_norm(x)))), k, v


class Decoder(nn.Module):
    def __init__(s):
        super().__init__()
        s.layers = nn.ModuleList([DLayer() for _ in range(10)])
        s.layernorm_embedding, s.layer_norm = nn.LayerNorm(1024), nn.LayerNorm(1024)
        s.lm_head = nn.Linear(1024, 72512, bias=False)

    def forward(s, inputs_embeds, attention_bias, *past):
        x = s.layernorm_embedding(inputs_embeds)
        present = []
        for i, l in enumerate(s.layers):
            x, k, v = l(x, past[2 * i], past[2 * i + 1], attention_bias)
            present += [k, v]
        return (s.lm_head(s.layer_norm(x[:, -1:])), *present)


class Embed(nn.Module):
    def __init__(s):
        super().__init__()
        s.embed_tokens = nn.Embedding(72512, 1024)

    def forward(s, ids):
        return s.embed_tokens(ids) * 32.0


def load():
    w = {k: v.float() for k, v in load_file(SNAP + "model.safetensors").items()}
    vis, dec, emb = Vision(), Decoder(), Embed()
    vs = {"patch_embed.weight": w["vision_tower.patch_embed.weight"],
          "pos_grid": w["vision_tower.pos_embed"].reshape(128, 128, 1152),
          "cls_token": w["vision_tower.cls_token"]}
    for k, v in w.items():
        if k.startswith("vision_tower.blocks."):
            n = k[len("vision_tower.blocks."):].replace("attn.", "").replace("mlp.", "")
            vs["blocks." + n] = v
    nk = "vision_tower.neck."
    vs["conv1.weight"] = w[nk + "conv1.weight"].reshape(1024, 1152)
    vs["conv1.bias"] = w[nk + "conv1.bias"]
    vs["conv2.weight"] = w[nk + "conv2.weight"].reshape(1024, 4 * 1024)  # MLX [out,1,4,in] -> [out, kw*in]
    for a, b in (("ln1", "layer_norm1"), ("ln2", "layer_norm2"), ("ln3", "layer_norm3"), ("sum_proj", "sum_proj")):
        for p in ("weight", "bias"):
            vs[f"{a}.{p}"] = w[f"{nk}{b}.{p}"]
    vis.load_state_dict(vs, strict=True)
    ds = {k[len("language_model."):].replace("self_attn.", ""): v for k, v in w.items()
          if k.startswith("language_model.") and "embed_tokens" not in k}
    ds["lm_head.weight"] = w["language_model.embed_tokens.weight"]
    dec.load_state_dict(ds, strict=True)
    emb.load_state_dict({"embed_tokens.weight": w["language_model.embed_tokens.weight"]}, strict=True)
    return vis.eval(), dec.eval(), emb.eval()


# ---- preprocessing (mirrors processing_nemotron_parse_v3_5 / vision.py) ----
def resize_weights(source, target, area=False):
    if area:
        m = np.zeros((target, source), np.float32)
        for i in range(target):
            a, b = i * source // target, ((i + 1) * source + target - 1) // target
            m[i, a:b] = 1 / (b - a)
        return m
    scale = source / target
    support = max(scale, 1.0)
    centers = (np.arange(target, dtype=np.float32) + 0.5) * scale - 0.5
    m = np.maximum(0, 1 - np.abs(centers[:, None] - np.arange(source, dtype=np.float32)) / support)
    return (m / m.sum(1, keepdims=True)).astype(np.float32)


def sample_matrix(count, content, target):
    starts = np.arange(count, dtype=np.float32) * 16
    extent = np.clip(content - starts, 0, 16)
    c = np.clip((np.minimum(starts + 0.5 * extent, content) / content) * target - 0.5, 0, target - 1)
    c0 = np.floor(c).astype(int)
    c1 = np.minimum(c0 + 1, target - 1)
    wt = c - c0
    m = np.zeros((count, target), np.float32)
    m[np.arange(count), c0] += 1 - wt
    m[np.arange(count), c1] += wt
    return m


def preprocess(path):
    from PIL import Image
    img = Image.open(path).convert("RGB")
    W, H = img.size
    nh, nw = H, W
    if nh > 2048:
        nh, nw = 2048, int(2048 * (W / H))
    if nw > 1664:
        nw, nh = 1664, int(1664 / (W / H))
    if (nw, nh) != (W, H):
        img = img.resize((nw, nh), Image.BILINEAR)
    a = np.asarray(img)
    h, w = a.shape[:2]
    ph, pw = (h + 15) // 16 * 16, (w + 63) // 64 * 64
    a = np.pad(a, ((0, ph - h), (0, pw - w), (0, 0)), constant_values=255).astype(np.float32) / 255
    a = ((a - MEAN) / STD).transpose(2, 0, 1)
    patches = a.reshape(3, ph // 16, 16, pw // 16, 16).transpose(1, 3, 0, 2, 4).reshape(-1, 768)
    rows, cols = ph // 16, pw // 16
    cr, cc = (h + 15) // 16, (w + 15) // 16
    area = min(cr, cc) == 1
    wy = sample_matrix(rows, h, cr) @ resize_weights(128, cr, area)
    wx = sample_matrix(cols, w, cc) @ resize_weights(128, cc, area)
    return patches.astype(np.float32), wy.astype(np.float32), wx.astype(np.float32)


def prompt_ids():
    from tokenizers import Tokenizer
    tok = Tokenizer.from_file(SNAP + "tokenizer.json")
    return tok, tok.encode(PROMPT, add_special_tokens=False).ids


def export(out):
    vis, dec, emb = load()
    os.makedirs(out + "/onnx", exist_ok=True)
    kw = dict(dynamo=False, opset_version=17, do_constant_folding=True)
    with torch.no_grad():
        torch.onnx.export(emb, (torch.zeros(1, 3, dtype=torch.long),), f"{out}/onnx/embed_tokens.onnx",
                          input_names=["input_ids"], output_names=["inputs_embeds"],
                          dynamic_axes={"input_ids": {1: "T"}, "inputs_embeds": {1: "T"}}, **kw)
        past = [torch.zeros(1, 8, 2, 64) for _ in range(20)]
        names = [f"past_key_values.{i}.{kv}" for i in range(10) for kv in ("key", "value")]
        pres = [f"present.{i}.{kv}" for i in range(10) for kv in ("key", "value")]
        torch.onnx.export(dec, (torch.zeros(1, 3, 1024), torch.zeros(3, 5), *past),
                          f"{out}/onnx/decoder_model_merged.onnx",
                          input_names=["inputs_embeds", "attention_bias", *names], output_names=["logits", *pres],
                          dynamic_axes={"inputs_embeds": {1: "T"}, "attention_bias": {0: "T", 1: "S"},
                                        **{n: {2: "P"} for n in names},
                                        **{n: {2: "S"} for n in pres}}, **kw)
        r, c = 8, 12
        torch.onnx.export(vis, (torch.zeros(r * c, 768), torch.zeros(r, 128), torch.zeros(c, 128)),
                          f"{out}/onnx/vision_encoder.onnx", input_names=["patches", "pos_wy", "pos_wx"],
                          output_names=["image_embeds"],
                          dynamic_axes={"patches": {0: "N"}, "pos_wy": {0: "R"}, "pos_wx": {0: "C"},
                                        "image_embeds": {1: "M"}}, **kw)
    for f in ("tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "LICENSE",
              "THIRD_PARTY_NOTICES.md", "TOKENIZER_ATTRIBUTION.md", "config.json", "preprocessor_config.json"):
        if os.path.exists(SNAP + f):
            shutil.copy(SNAP + f, out)


def quantize(out, name, bits=4):
    import onnx
    from onnxruntime.quantization.matmul_nbits_quantizer import (
        DefaultWeightOnlyQuantConfig, MatMulNBitsQuantizer)
    cfg = DefaultWeightOnlyQuantConfig(block_size=32, is_symmetric=False, bits=bits,
                                       op_types_to_quantize=("MatMul", "Gather"),
                                       quant_axes=(("MatMul", 0), ("Gather", 1)))
    q = MatMulNBitsQuantizer(onnx.load(f"{out}/onnx/{name}.onnx"), algo_config=cfg)
    q.process()
    dst = f"{out}/onnx/{name}_q{bits}.onnx"
    # onnx appends to an existing external-data file (older versions) or
    # refuses (newer): a re-run once left a dead second copy that doubled the
    # download, so start from scratch
    for f in (dst, f"{dst}_data"):
        if os.path.exists(f):
            os.remove(f)
    onnx.save(q.model.model, dst, save_as_external_data=True, location=f"{name}_q{bits}.onnx_data",
              all_tensors_to_one_file=True, size_threshold=0)
    print("quantized", dst)


def generate(run_vision, run_embed, run_decoder, image, max_new=8192, rep=float(os.environ.get("REP", 1.0))):
    """Greedy decoding, as production sends it (temperature 0, no repetition
    penalty); REP=1.1 applies the card's penalty over the whole context."""
    import time
    tok, ids = prompt_ids()
    t0 = time.time()
    patches, wy, wx = preprocess(image)
    img = run_vision(patches, wy, wx)
    t1 = time.time()
    x = np.concatenate([img, run_embed(np.array([ids]))], 1)
    past = [np.zeros((1, 8, 0, 64), np.float32) for _ in range(20)]
    seen, out = list(ids), []
    for _ in range(max_new):
        t, p = x.shape[1], past[0].shape[2]
        bias = np.where(np.arange(p + t)[None, :] > np.arange(t)[:, None] + p, -np.inf, 0).astype(np.float32)
        logits, *past = run_decoder(x, bias, past)
        l = logits[0, -1].astype(np.float64)
        if rep != 1.0:
            sel = np.array(sorted(set(seen)))
            l[sel] = np.where(l[sel] > 0, l[sel] / rep, l[sel] * rep)
        nxt = int(l.argmax())
        if nxt == 2:
            break
        out.append(nxt)
        seen.append(nxt)
        x = run_embed(np.array([[nxt]]))
    t2 = time.time()
    return tok.decode(out, skip_special_tokens=False), dict(vision_s=t1 - t0, decode_s=t2 - t1,
                                                              tokens=len(out), prefix=img.shape[1])


def ort_runner(out, suffix=""):
    import onnxruntime as ort
    so = ort.SessionOptions()
    # per-graph override, e.g. SFX_vision_encoder=_q8 (empty string = fp32)
    s = {n: ort.InferenceSession(f"{out}/onnx/{n}{os.environ.get('SFX_' + n, suffix)}.onnx", so,
                                 providers=["CPUExecutionProvider"])
         for n in ("vision_encoder", "embed_tokens", "decoder_model_merged")}
    names = [f"past_key_values.{i}.{kv}" for i in range(10) for kv in ("key", "value")]
    return (lambda p, wy, wx: s["vision_encoder"].run(None, {"patches": p, "pos_wy": wy, "pos_wx": wx})[0],
            lambda ids: s["embed_tokens"].run(None, {"input_ids": ids.astype(np.int64)})[0],
            lambda x, b, past: s["decoder_model_merged"].run(
                None, {"inputs_embeds": x, "attention_bias": b, **dict(zip(names, past))}))


def torch_runner():
    vis, dec, emb = load()
    t = torch.from_numpy

    def dr(x, b, past):
        with torch.no_grad():
            return [o.numpy() for o in dec(t(x), t(b), *[t(p) for p in past])]
    def vr(p, wy, wx):
        with torch.no_grad():
            return vis(t(p), t(wy), t(wx)).numpy()

    def er(ids):
        with torch.no_grad():
            return emb(t(ids)).numpy()
    return vr, er, dr


if __name__ == "__main__":
    out = sys.argv[1]
    cmd = sys.argv[2] if len(sys.argv) > 2 else "export"
    if cmd == "export":
        export(out)
    elif cmd == "quantize":
        # quantize OUT quantize [BITS [GRAPH...]]
        bits = int(sys.argv[3]) if len(sys.argv) > 3 else 4
        for n in sys.argv[4:] or ("vision_encoder", "embed_tokens", "decoder_model_merged"):
            quantize(out, n, bits)
    elif cmd in ("torch", "ort", "ort_q4"):
        # model_server/.venv/bin/python nemotron_export.py OUT ort_q4 IMAGE... -> JSON lines
        runner = torch_runner() if cmd == "torch" else ort_runner(out, "_q4" if cmd == "ort_q4" else "")
        for image in sys.argv[3:]:
            text, stats = generate(*runner, image, max_new=int(os.environ.get("MAX_NEW", 8192)))
            print(json.dumps({"spec": os.path.basename(image).rsplit(".", 1)[0], "raw": text, **stats},
                             ensure_ascii=False), flush=True)
