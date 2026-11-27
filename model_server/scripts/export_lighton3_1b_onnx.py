"""LightOnOCR-3-1B for transformers.js, by weight swap.

LightOnOCR-3-1B keeps LightOnOCR-2-1B's architecture exactly (same config
dimensions, rope settings and tied embeddings; see its model card). So rather
than writing a new exporter, we take onnx-community's fp32 LightOnOCR-2-1B
graphs, which transformers.js 4.3 is known to run, and replace their weights:

  1. every graph initializer is matched, by exact value, to a LightOnOCR-2-1B
     checkpoint tensor (or its transpose, as the exporter stores MatMul
     weights [in, out]);
  2. it is replaced by the LightOnOCR-3-1B tensor of the same name (same
     layout, same transpose);
  3. the graphs are quantized like onnx-community's `*_q4` files: 4-bit,
     asymmetric, block 32, MatMul -> MatMulNBits, embedding Gather ->
     GatherBlockQuantized.

Initializers that match no checkpoint tensor (constants such as rope tables)
are kept; the script lists them so a mismatch can't pass silently.

    uv run --with onnx-ir python scripts/export_lighton3_1b_onnx.py SRC_ONNX_DIR OUT_DIR

SRC_ONNX_DIR: a download of onnx-community/LightOnOCR-2-1B-ONNX with
onnx/{vision_encoder,embed_tokens,decoder_model_merged}.onnx (+ data).
Both checkpoints are read from the Hugging Face cache.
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
ROPE_TABLES = {"cos_cache", "sin_cache"}
HUB = os.path.expanduser("~/.cache/huggingface/hub")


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


def new_name(old_name):
    """LightOnOCR-2-1B checkpoint name -> LightOnOCR-3-1B name. Only the text
    model's prefix differs; vision encoder and projection names are equal."""
    p = "model.language_model."
    return "language_model.model." + old_name[len(p):] if old_name.startswith(p) else old_name


def main(src, out):
    old = safetensors("lightonai/LightOnOCR-2-1B")
    new = safetensors("lightonai/LightOnOCR-3-1B")

    pairs = {}
    for n, a in old.items():
        m = new_name(n)
        if m not in new or new[m].shape != a.shape:
            sys.exit(f"can't pair {n} {a.shape} with {m}")
        pairs[n] = m
    if len(pairs) != len(new):
        sys.exit(f"checkpoints differ: {len(pairs)} vs {len(new)} tensors")

    # value -> (checkpoint name, transposed?). Identical old tensors (e.g.
    # untrained norms) are only allowed if their new counterparts are equal too.
    lookup = {}
    for n, a in old.items():
        for k, t in [(key(a), False)] + ([(key(a.T), True)] if a.ndim == 2 else []):
            if k in lookup:
                other = lookup[k][0]
                if not np.array_equal(new[pairs[other]], new[pairs[n]]):
                    sys.exit(f"ambiguous: {n} and {other} are equal in LightOn-2 but not in 3-1B")
            else:
                lookup[k] = (n, t)

    os.makedirs(f"{out}/onnx", exist_ok=True)
    for g in GRAPHS:
        m = onnx.load(f"{src}/onnx/{g}.onnx")
        replaced, kept = 0, []
        for init in m.graph.initializer:
            a = numpy_helper.to_array(init)
            if a.dtype != np.float32 or a.size < 2:
                continue
            hit = lookup.get(key(a))
            if not hit:
                kept.append((init.name, a.shape))
                continue
            name, transposed = hit
            b = new[pairs[name]]
            b = b.T if transposed else b
            init.CopyFrom(numpy_helper.from_array(np.ascontiguousarray(b, np.float32), init.name))
            replaced += 1
        # rope tables are computed from rope_theta/head_dim, identical in both
        # configs, so they're expected to stay as they are
        big = [k for k in kept if np.prod(k[1]) >= 4096 and k[0] not in ROPE_TABLES]
        print(f"{g}: replaced {replaced}, kept {len(kept)} (large: {big[:8]})")
        if big:
            sys.exit(f"{g}: large initializers matched no checkpoint tensor; refusing to continue")
        fp32 = f"{out}/onnx/{g}.onnx"
        onnx.save(m, fp32, save_as_external_data=True, all_tensors_to_one_file=True,
                  location=f"{g}.onnx_data", size_threshold=1024)
        quantize(fp32, f"{out}/onnx/{g}_q4.onnx")

    for f in glob.glob(f"{src}/*.json") + glob.glob(f"{src}/*.jinja"):
        shutil.copy(f, out)
    # Tokenizer, processor and chat template stay LightOnOCR-2's: the
    # vocabulary, special tokens and template are identical, and 3-1B's
    # tokenizer_config.json uses a newer format transformers.js 4.3 can't read
    # (no embedded chat_template, LightOnOCRProcessor).


def quantize(src, dst):
    from onnxruntime.quantization.matmul_nbits_quantizer import (
        DefaultWeightOnlyQuantConfig, MatMulNBitsQuantizer)

    cfg = DefaultWeightOnlyQuantConfig(
        block_size=32, is_symmetric=False, bits=4,
        op_types_to_quantize=("MatMul", "Gather"), quant_axes=(("MatMul", 0), ("Gather", 1)))
    q = MatMulNBitsQuantizer(onnx.load(src), algo_config=cfg)
    q.process()
    # transformers.js expects the weights in <graph>.onnx_data next to <graph>.onnx
    onnx.save(q.model.model, dst, save_as_external_data=True, all_tensors_to_one_file=True,
              location=os.path.basename(dst) + "_data", size_threshold=1024)
    print(f"  quantized -> {dst}")


if __name__ == "__main__":
    main(*sys.argv[1:3])


def relocate(path):
    """Point an already-saved graph's external data at <graph>.onnx_data."""
    m = onnx.load(path, load_external_data=False)
    loc = os.path.basename(path) + "_data"
    for t in m.graph.initializer:
        for e in t.external_data:
            if e.key == "location":
                e.value = loc
    onnx.save(m, path)
