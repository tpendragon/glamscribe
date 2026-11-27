"""LightOnOCR-3 1B / 0.8B for transformers.js, by weight swap.

Each small LightOnOCR-3 model keeps the exact architecture of a model that
onnx-community already exports for transformers.js:

  1b    LightOnOCR-3-1B   = LightOnOCR-2-1B's architecture (model card: "drop-in")
  0.8b  LightOnOCR-3-0.8B = Qwen3.5-0.8B (same config dimensions; no MTP head)
  4b    LightOnOCR-3-4B   = Qwen3.5-4B   (same config dimensions; no MTP head)
  chandra2  Chandra OCR 2 = Qwen3.5-4B   (Qwen3_5ForConditionalGeneration)

So instead of writing an exporter we take onnx-community's fp32 graphs of the
base model, which transformers.js 4.3 runs, and replace their weights:

  1. every float graph initializer is matched to a base-checkpoint tensor:
     exactly (as is or transposed: MatMul weights are stored [in, out]), or
     within float tolerance after a transform the exporter may have folded in
     (1 + w for Qwen3.5's offset RMSNorm, exp / -exp for linear-attention
     decay parameters);
  2. it is replaced by the LightOnOCR-3 tensor of the same name, put through
     the same transform;
  3. the graphs are quantized like onnx-community's `*_q4` files: 4-bit,
     asymmetric, block 32 (MatMul -> MatMulNBits, embedding Gather ->
     GatherBlockQuantized);
  4. Qwen3.5 decoders only: the linear-attention prefill's per-token Scan,
     which onnxruntime-web runs on the CPU one token at a time (~30 s before
     the first token), is replaced by the fused com.microsoft.LinearAttention
     op (scripts/chunk_gdn_prefill.py; first token ~3 s).

Weights over 2 GB are split into <graph>_q4.onnx_data, _data_1, ... as
onnx-community does (browsers can't take one buffer that big); the model's
`use_external_data_format` count in ocr.js must match.

Any float initializer that matches nothing stops the export unless it is a
known derived constant (rope tables), so a silent mismatch can't ship.

    uv run --with onnx-ir python scripts/export_lighton3_onnx.py PRESET SRC_ONNX_DIR OUT_DIR [--dry-run]

SRC_ONNX_DIR: a download of the preset's onnx-community repo with
onnx/{vision_encoder,embed_tokens,decoder_model_merged}.onnx (+ data) and its
json files. Both checkpoints are read from the Hugging Face cache.

Tokenizer, processor and chat template are the base repo's (transformers.js
4.3 reads that format) unless the preset says otherwise; the vocabularies are
checked to be identical.
"""
import glob
import hashlib
import json
import os
import shutil
import struct
import sys

import numpy as np
import onnx
from onnx import numpy_helper

GRAPHS = ["vision_encoder", "embed_tokens", "decoder_model_merged"]
HUB = os.path.expanduser("~/.cache/huggingface/hub")

PRESETS = {
    "1b": {
        "base_onnx": "onnx-community/LightOnOCR-2-1B-ONNX",
        "old": "lightonai/LightOnOCR-2-1B",
        "new": "lightonai/LightOnOCR-3-1B",
        # only the text model's prefix differs
        "rename": [("model.language_model.", "language_model.model.")],
        "skip_old": [],
        # LightOn-3-1B's tokenizer_config is a newer format transformers.js 4.3
        # can't read; vocab, special tokens and template are identical
        "copy_from_new": [],
    },
    "0.8b": {
        "base_onnx": "onnx-community/Qwen3.5-0.8B-ONNX",
        "old": "Qwen/Qwen3.5-0.8B",
        "new": "lightonai/LightOnOCR-3-0.8B",
        "rename": [],
        # Qwen3.5's multi-token-prediction head isn't in the generation graphs
        "skip_old": ["mtp."],
        # LightOn's chat template (image only, no prompt) and generation config
        "copy_from_new": ["chat_template.jinja", "generation_config.json"],
        "gdn": True,
    },
    "4b": {
        "base_onnx": "onnx-community/Qwen3.5-4B-ONNX",
        "old": "Qwen/Qwen3.5-4B",
        "new": "lightonai/LightOnOCR-3-4B",
        "rename": [],
        "skip_old": ["mtp."],
        "copy_from_new": ["chat_template.jinja", "generation_config.json"],
        "gdn": True,
    },
    # Chandra OCR 2 (datalab-to): a Qwen3.5-4B fine-tune; it takes a text
    # prompt (vlm_server/prompts/chandra_ocr.txt) and answers in HTML.
    "chandra2": {
        "base_onnx": "onnx-community/Qwen3.5-4B-ONNX",
        "old": "Qwen/Qwen3.5-4B",
        "new": "datalab-to/chandra-ocr-2",
        "rename": [],
        "skip_old": ["mtp."],
        # (its preprocessor_config has the same image settings as the base's
        # but no processor_class, so transformers.js would load no tokenizer)
        "copy_from_new": ["chat_template.jinja", "generation_config.json"],
        # its checkpoint also stores the MTP head and an lm_head identical to
        # the (tied) embeddings; neither is a separate graph weight
        "skip_new": ["mtp.", "lm_head."],
        "gdn": True,
    },
}

# derived constants that legitimately stay as they are (same rope settings)
DERIVED = {"cos_cache", "sin_cache", "model.inv_freq", "model.vision.inv_freq"}


def bf16(a):
    """Round float32 to the nearest bfloat16 (ties to even), kept as float32."""
    u = np.ascontiguousarray(a, np.float32).view(np.uint32)
    u = ((u + 0x7FFF + ((u >> 16) & 1)) & 0xFFFF0000).astype(np.uint32)
    return u.view(np.float32)

# f(checkpoint tensor, graph initializer shape) -> graph value
TRANSFORMS = {
    # conv weights stored as a MatMul weight: flatten to [out, in], transpose
    "flatT": (lambda a, shape: a.reshape(shape[1], shape[0]).T),
    "flat": (lambda a, shape: a.reshape(shape)),
    "plus1": (lambda a, shape: (a + np.float32(1)).reshape(shape)),
    "exp": (lambda a, shape: np.exp(a).reshape(shape)),
    "negexp": (lambda a, shape: (-np.exp(a)).reshape(shape)),
    # float32 checkpoint tensors the exporter stored rounded to bfloat16
    "bf16": (lambda a, shape: bf16(a).reshape(shape)),
}

# how a matched transform is applied to the new tensor, where that differs:
# keep LightOn's full float32 precision rather than re-rounding it
APPLY = {"bf16": (lambda a, shape: a.reshape(shape))}


def safetensors(repo):
    """name -> float32 array for every tensor of a cached checkpoint."""
    out = {}
    for path in glob.glob(f"{HUB}/models--{repo.replace('/', '--')}/snapshots/*/*.safetensors"):
        with open(path, "rb") as f:
            n = struct.unpack("<Q", f.read(8))[0]
            header = json.loads(f.read(n))
            base = 8 + n
            for name, info in header.items():
                if name == "__metadata__":
                    continue
                a, b = info["data_offsets"]
                f.seek(base + a)
                raw = f.read(b - a)
                dt = info["dtype"]
                if dt == "BF16":
                    arr = (np.frombuffer(raw, np.uint16).astype(np.uint32) << 16).view(np.float32)
                elif dt == "F32":
                    arr = np.frombuffer(raw, np.float32)
                elif dt == "F16":
                    arr = np.frombuffer(raw, np.float16).astype(np.float32)
                else:
                    continue
                out[name] = arr.reshape(info["shape"])
    if not out:
        sys.exit(f"no cached weights for {repo}")
    return out


def key(arr):
    a = np.ascontiguousarray(arr, dtype=np.float32)
    return (a.shape, hashlib.sha1(a.tobytes()).hexdigest())


def renamed(name, rules):
    for a, b in rules:
        if name.startswith(a):
            return b + name[len(a):]
    return name


def pair_checkpoints(p, old, new):
    pairs = {}
    for n, a in old.items():
        if any(n.startswith(s) for s in p["skip_old"]):
            continue
        m = renamed(n, p["rename"])
        if m not in new or new[m].shape != a.shape:
            sys.exit(f"can't pair {n} {a.shape} with {m}")
        pairs[n] = m
    extra = [n for n in new if any(n.startswith(s) for s in p.get("skip_new", []))]
    if "lm_head.weight" in extra:
        emb = next(m for m in pairs.values() if m.endswith("embed_tokens.weight"))
        if not np.array_equal(new["lm_head.weight"], new[emb]):
            sys.exit("lm_head differs from the tied embeddings")
    if len(pairs) != len(new) - len(extra):
        sys.exit(f"checkpoints differ: {len(pairs)} paired vs {len(new)} new tensors")
    return pairs


def build_lookup(old, new, pairs):
    """Exact value -> (old name, layout); identical old tensors are only
    allowed when their new counterparts are equal too."""
    lookup = {}
    for n in pairs:
        a = old[n]
        for k, t in [(key(a), "id")] + ([(key(a.T), "T")] if a.ndim == 2 else []):
            if k in lookup and not np.array_equal(new[pairs[lookup[k][0]]], new[pairs[n]]):
                sys.exit(f"ambiguous: {n} and {lookup[k][0]} are equal in the base but not in LightOn-3")
            lookup.setdefault(k, (n, t))
    return lookup


def by_size(old, pairs):
    out = {}
    for n in pairs:
        out.setdefault(old[n].size, []).append(n)
    return out


def find_transformed(a, old, sizes, pairs, new):
    """(old name, transform) whose transformed value is close to `a`, if it
    is unique (or all candidates map to equal new tensors)."""
    hits = []
    for n in sizes.get(a.size, []):
        for t, f in TRANSFORMS.items():
            if len(a.shape) != 2 and t == "flatT":
                continue
            try:
                v = f(old[n], a.shape)
            except ValueError:
                continue
            if v.shape == a.shape and np.allclose(v, a, rtol=1e-5, atol=1e-6):
                hits.append((n, t))
    if not hits:
        return None
    # fine if every candidate would write the same value
    first = apply(new[pairs[hits[0][0]]], hits[0][1], a.shape)
    if all(np.array_equal(apply(new[pairs[n]], t, a.shape), first) for n, t in hits[1:]):
        return hits[0]
    sys.exit(f"ambiguous transformed match for initializer of shape {a.shape}: {hits[:4]}")


def apply(arr, layout, shape):
    if layout == "T":
        arr = arr.T
    elif layout in TRANSFORMS:
        arr = APPLY.get(layout, TRANSFORMS[layout])(arr, shape)
    return np.ascontiguousarray(arr, np.float32).reshape(shape)


def main(preset, src, out, dry_run=False):
    p = PRESETS[preset]
    old, new = safetensors(p["old"]), safetensors(p["new"])
    pairs = pair_checkpoints(p, old, new)
    lookup = build_lookup(old, new, pairs)
    sizes = by_size(old, pairs)

    os.makedirs(f"{out}/onnx", exist_ok=True)
    for g in GRAPHS:
        m = onnx.load(f"{src}/onnx/{g}.onnx")
        counts, unmatched, derived = {}, [], []
        for init in m.graph.initializer:
            a = numpy_helper.to_array(init)
            if a.dtype != np.float32 or a.size < 2:
                continue
            hit = lookup.get(key(a)) or find_transformed(a, old, sizes, pairs, new)
            if not hit:
                (derived if init.name in DERIVED else unmatched).append((init.name, a.shape))
                continue
            name, layout = hit
            counts[layout] = counts.get(layout, 0) + 1
            if not dry_run:
                init.CopyFrom(numpy_helper.from_array(apply(new[pairs[name]], layout, a.shape), init.name))
        print(f"{g}: replaced {counts}, derived kept {[d[0] for d in derived]}, unmatched {unmatched[:10]}")
        if unmatched:
            sys.exit(f"{g}: {len(unmatched)} initializers matched no checkpoint tensor; refusing to continue")
        if dry_run:
            continue
        fp32 = f"{out}/onnx/{g}.onnx"
        onnx.save(m, fp32, save_as_external_data=True, all_tensors_to_one_file=True,
                  location=f"{g}.onnx_data", size_threshold=1024)
        del m
        q4 = f"{out}/onnx/{g}_q4.onnx"
        quantize(fp32, q4)
        if g == "decoder_model_merged" and p.get("gdn"):
            fast_prefill(q4)

    if dry_run:
        return
    for f in glob.glob(f"{src}/*.json") + glob.glob(f"{src}/*.jinja"):
        shutil.copy(f, out)
    snap = glob.glob(f"{HUB}/models--{p['new'].replace('/', '--')}/snapshots/*/")[0]
    for f in p["copy_from_new"]:
        shutil.copy(os.path.join(snap, f), out)
    # transformers.js 4.3 takes the chat template from tokenizer_config.json,
    # not chat_template.jinja: put LightOn's there too. (Base Qwen3.5-4B's
    # template turns thinking on by default, and the model then "thinks"
    # instead of transcribing.)
    if "chat_template.jinja" in p["copy_from_new"]:
        set_chat_template(f"{out}/tokenizer_config.json", os.path.join(snap, "chat_template.jinja"))
    # LightOn's generation_config disables the KV cache (a training leftover);
    # transformers.js would honour that and decode without it
    gen = f"{out}/generation_config.json"
    cfg = json.load(open(gen))
    cfg.pop("use_cache", None)
    # stop at the end of the chat turn too: Chandra's generation_config names
    # only <|endoftext|>, so transformers.js would run on past <|im_end|> into
    # a new "assistant" turn (vLLM also stops on the tokenizer's eos)
    eos = cfg.get("eos_token_id")
    eos = eos if isinstance(eos, list) else [eos] if eos is not None else []
    tok = json.load(open(f"{out}/tokenizer_config.json"))
    ids = {t["content"]: t["id"] for t in json.load(open(f"{out}/tokenizer.json"))["added_tokens"]}
    if tok.get("eos_token") in ids and ids[tok["eos_token"]] not in eos:
        cfg["eos_token_id"] = [ids[tok["eos_token"]]] + eos
    json.dump(cfg, open(gen, "w"), indent=2)
    check_vocab(f"{out}/tokenizer.json", os.path.join(snap, "tokenizer.json"))


def set_chat_template(tokenizer_config, template):
    cfg = json.load(open(tokenizer_config))
    cfg["chat_template"] = open(template).read()
    json.dump(cfg, open(tokenizer_config, "w"), indent=2, ensure_ascii=False)


def check_vocab(ours, theirs):
    a, b = json.load(open(ours)), json.load(open(theirs))
    if a["model"]["vocab"] != b["model"]["vocab"]:
        sys.exit("tokenizer vocabularies differ")
    ta = {t["content"]: t["id"] for t in a["added_tokens"]}
    tb = {t["content"]: t["id"] for t in b["added_tokens"]}
    if ta != tb:
        diff = {k: (ta.get(k), tb.get(k)) for k in set(ta) | set(tb) if ta.get(k) != tb.get(k)}
        sys.exit(f"added tokens differ: {diff}")
    print("tokenizer: vocabulary and special tokens identical")


def quantize(src, dst):
    from onnxruntime.quantization.matmul_nbits_quantizer import (
        DefaultWeightOnlyQuantConfig, MatMulNBitsQuantizer)

    cfg = DefaultWeightOnlyQuantConfig(
        block_size=32, is_symmetric=False, bits=4,
        op_types_to_quantize=("MatMul", "Gather"), quant_axes=(("MatMul", 0), ("Gather", 1)))
    q = MatMulNBitsQuantizer(onnx.load(src), algo_config=cfg)
    q.process()
    files = save_split(q.model.model, dst)
    print(f"  quantized -> {dst} ({files} data file{'s' if files > 1 else ''})")


MAX_DATA_FILE = 2 * 1024**3 - 64 * 1024**2  # a little under 2 GiB


def save_split(model, dst):
    """Save with weights in <dst>_data, <dst>_data_1, ... each under 2 GiB
    (what transformers.js loads with use_external_data_format: N). Returns N."""
    from onnx.external_data_helper import set_external_data

    base = os.path.basename(dst) + "_data"
    out_dir = os.path.dirname(dst)
    idx, used, handles = 0, 0, {}
    try:
        for t in model.graph.initializer:
            if not t.HasField("raw_data") or len(t.raw_data) < 1024:
                continue
            n = len(t.raw_data)
            if used and used + n > MAX_DATA_FILE:
                idx, used = idx + 1, 0
            name = base if idx == 0 else f"{base}_{idx}"
            f = handles.get(name) or handles.setdefault(name, open(os.path.join(out_dir, name), "wb"))
            f.write(t.raw_data)
            set_external_data(t, location=name, offset=used, length=n)
            t.ClearField("raw_data")
            t.data_location = onnx.TensorProto.EXTERNAL
            used += n
    finally:
        for f in handles.values():
            f.close()
    onnx.save(model, dst)
    return max(1, len(handles))


def fast_prefill(q4):
    """Swap the decoder's per-token linear-attention Scan for the fused
    LinearAttention op, in place (verified against the Scan on CPU)."""
    import subprocess
    # same basename in a subfolder: the data files are hard-linked, unchanged,
    # so only the small .onnx moves back over the original
    tmp_dir = os.path.join(os.path.dirname(q4), "linattn")
    tmp = os.path.join(tmp_dir, os.path.basename(q4))
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "chunk_gdn_prefill.py")
    subprocess.run([sys.executable, script, q4, tmp, "--mode", "linear_attention",
                    "--verify", "--verify-lengths", "37,200"], check=True)
    os.replace(tmp, q4)
    shutil.rmtree(tmp_dir)
    print(f"  fast prefill -> {q4}")


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    main(*args[:3], dry_run="--dry-run" in sys.argv)
