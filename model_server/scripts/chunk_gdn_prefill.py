"""Replace the per-token ``Scan`` in Qwen3.5 Gated-DeltaNet prefill branches.

Usage
-----
    python scripts/chunk_gdn_prefill.py IN_DECODER.onnx OUT_DECODER.onnx [--verify]
        [--mode chunked|linear_attention] [--chunk 64] [--copy-data hardlink|copy]
        [--verify-lengths 1,37,64,200,1100] [--embed PATH/embed_tokens_q4.onnx]

IN_DECODER.onnx is an onnx-community style Qwen3.5 ``decoder_model_merged*.onnx``
(0.8B, 4B, LightOnOCR-3, Chandra 2 ... any graph built by the same exporter).
Only the ``else_branch`` (prefill) of every ``/model/layers.N/gdn/If`` node is
edited; the ``Scan`` node inside it is swapped for an equivalent computation.
Every original initializer keeps its external-data reference untouched, so the
original ``<IN>.onnx_data`` is reused byte-for-byte: it is hard-linked (or
copied) to ``<OUT>.onnx_data`` and the location fields are rewritten to that
basename. The few new constants (64x64 masks, identity, scalars) are small and
are stored inline in the .onnx proto.

Modes
-----
``chunked`` (default)
    Standard ONNX ops only (MatMul, Mul, Add, Sub, Exp, CumSum, Where, Pad,
    Reshape, Transpose, Slice, Gather, Loop). Within each chunk of C tokens
    the UT/WY form is used; the only sequential part is a ``Loop`` over
    ceil(T/C) chunks doing two small matmuls per head per step. Everything
    else (intra-chunk attention, the triangular inverse, the output) is
    batched outside the loop.

``linear_attention``
    Replace the Scan with one ``com.microsoft.LinearAttention``
    (update_rule='gated_delta'). onnxruntime >= 1.24-ish ships this op with
    CPU, CUDA and native WebGPU kernels (it is present in the onnxruntime-web
    1.31 dev build bundled by transformers.js 4.3.2). Use this if the
    browser's ORT has it; it is a single fused kernel.

Math found in the original graph (per layer, prefill branch)
------------------------------------------------------------
    qkv  = SiLU(causal_depthwise_conv1d(concat(past_conv[..., 1:], x_qkv)))
    q, k, v = split(qkv) -> [B, T, H, Dk], [B, T, H, Dk], [B, T, H, Dv]
    q <- q / sqrt(sum(q^2) + 1e-6);   k <- k / sqrt(sum(k^2) + 1e-6)   (L2 norm)
    q <- q * Dk^-0.5                  (scale applied before the Scan)
    beta = sigmoid(b)                                         [B, T, H]
    g    = -exp(A_log) * softplus(a + dt_bias)   (log decay, <= 0)  [B, T, H]
    Scan over t (axis 2 of [B, H, T, *]), state S [B, H, Dk, Dv] =
    past_recurrent:
        S      = exp(g_t) * S
        kv     = S^T k_t                       (sum over Dk)      [Dv]
        delta  = beta_t * (v_t - kv)
        S      = S + k_t delta^T               (outer product)
        y_t    = S^T q_t                                          [Dv]
    final S -> present_recurrent;  y -> RMSNorm * SiLU(z) * w -> out_proj.

    i.e. the gated delta rule  S_t = e^{g_t}(I - b_t k_t k_t^T) S_{t-1} + b_t k_t v_t^T.

Chunked equivalent (chunk size C, chunk index n, in-chunk positions i, j)
-------------------------------------------------------------------------
    Pad T to a multiple of C with q = k = v = 0, beta = 0, g = 0: such
    tokens leave S unchanged (decay e^0 = 1, rank-1 update with k = 0) and
    their outputs are sliced off.
    G_i      = sum_{j<=i} g_j                (CumSum inside the chunk)
    D_ij     = exp(G_i - G_j) if i >= j else 0   (masked *before* exp; all
               exponents <= 0 so nothing overflows)
    A_ij     = beta_i (k_i . k_j) D_ij  for i > j (strictly lower)
    T        = (I + A)^-1, computed without a loop by block doubling:
               T_1 = I;  T_2s = T_s - T_s (A o M_s) T_s  for s = 1, 2, 4, .., C/2
               (M_s selects the lower-left s x s block inside each 2s x 2s
               diagonal block). This is exact block forward substitution and is
               numerically stable; the Neumann product (I-A)(I+A^2)(I+A^4)...
               is NOT (catastrophic cancellation for near-collinear keys with
               beta ~ 1, observed rel. error 1e10).
    W        = T (beta * e^{G} * K)           [C, Dk]
    U        = T (beta * V)                   [C, Dv]
    Qd       = e^{G} * Q,   P = (Q K^T) * D (lower incl. diagonal)
    Kd       = e^{G_last - G} * K,  a = e^{G_last}
    Loop over chunks n = 0..N-1 (S = past_recurrent):
        Vnew_n   = U_n - W_n S
        Sprev_n  = S
        S        = a_n S + Kd_n^T Vnew_n
    After the loop (batched):  Y_n = Qd_n Sprev_n + P_n Vnew_n.
    Final S is present_recurrent.

Verification (--verify) runs the original and rewritten decoders on onnxruntime
CPU with realistic token embeddings (via the sibling embed_tokens model when
present) for several prompt lengths, a continued prefill with non-zero incoming
states, and a few decode steps, and compares logits and every present_* output.
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys
import time

import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper

CONST_PREFIX = "/gdn_chunked/const"


# --------------------------------------------------------------------------
# graph helpers
# --------------------------------------------------------------------------
class Builder:
    """Accumulates nodes with unique names under a prefix."""

    def __init__(self, prefix: str):
        self.prefix = prefix
        self.nodes: list[onnx.NodeProto] = []
        self.count = 0

    def op(self, op_type, inputs, n_out=1, name=None, outputs=None, domain=None, **attrs):
        self.count += 1
        base = f"{self.prefix}/{name or op_type}_{self.count}"
        if outputs is None:
            outputs = [f"{base}/out{i}" for i in range(n_out)]
        node = helper.make_node(op_type, inputs, outputs, name=base, domain=domain, **attrs)
        self.nodes.append(node)
        return outputs[0] if len(outputs) == 1 else outputs


class Consts:
    """Shared, inline (non-external) constants stored as main-graph initializers."""

    def __init__(self, graph: onnx.GraphProto):
        self.graph = graph
        self.names = {i.name for i in graph.initializer}

    def get(self, key: str, array: np.ndarray) -> str:
        name = f"{CONST_PREFIX}/{key}"
        if name not in self.names:
            self.graph.initializer.append(numpy_helper.from_array(array, name))
            self.names.add(name)
        return name

    def i64(self, values, key=None):
        arr = np.array(values, dtype=np.int64)
        return self.get(key or f"i64_{'_'.join(map(str, arr.reshape(-1).tolist()))}_r{arr.ndim}", arr)

    def f32(self, value, key):
        return self.get(key, np.array(value, dtype=np.float32))


def static_dims(graph, name):
    """Return the static dims of a value (graph input / value_info), None for symbolic."""
    for vi in list(graph.input) + list(graph.value_info) + list(graph.output):
        if vi.name == name:
            return [d.dim_value if d.HasField("dim_value") else None for d in vi.type.tensor_type.shape.dim]
    return None


def find_gdn_scans(graph):
    """Yield (if_node, else_branch_graph, scan_node) for every GDN prefill branch."""
    for node in graph.node:
        if node.op_type != "If":
            continue
        for attr in node.attribute:
            if attr.name != "else_branch":
                continue
            scans = [n for n in attr.g.node if n.op_type == "Scan"]
            if scans:
                assert len(scans) == 1, f"{node.name}: expected one Scan, found {len(scans)}"
                yield node, attr.g, scans[0]


def check_scan_is_gated_delta(scan):
    """Assert the Scan body is exactly the gated delta rule recurrence we expect."""
    body = next(a.g for a in scan.attribute if a.name == "body")
    ops = [n.op_type for n in body.node]
    expected = ["Exp", "Unsqueeze", "Unsqueeze", "Mul", "Unsqueeze", "Mul", "ReduceSum", "Sub",
                "Unsqueeze", "Mul", "Unsqueeze", "Mul", "Add", "Unsqueeze", "Mul", "ReduceSum"]
    if ops != expected:
        raise SystemExit(f"{scan.name}: unexpected Scan body {ops}; refusing to rewrite")
    attrs = {a.name: helper.get_attribute_value(a) for a in scan.attribute if a.name != "body"}
    if attrs.get("num_scan_inputs") != 5 or list(attrs.get("scan_input_axes", [])) != [2] * 5 \
            or list(attrs.get("scan_output_axes", [])) != [2]:
        raise SystemExit(f"{scan.name}: unexpected Scan attributes {attrs}")
    if len(scan.input) != 6 or len(scan.output) != 2:
        raise SystemExit(f"{scan.name}: unexpected Scan arity")


# --------------------------------------------------------------------------
# chunked replacement
# --------------------------------------------------------------------------
def build_chunked(prefix, scan, H, Dk, Dv, C, consts: Consts):
    S0, q, k, v, beta, g = scan.input
    S_final, Y = scan.output
    b = Builder(prefix)

    mask_incl = consts.get(f"tril_incl_bool_{C}", np.tril(np.ones((C, C), dtype=bool)))
    mask_incl_f = consts.get(f"tril_incl_f32_{C}", np.tril(np.ones((C, C), dtype=np.float32)))
    mask_strict_f = consts.get(f"tril_strict_f32_{C}", np.tril(np.ones((C, C), dtype=np.float32), -1))
    eye = consts.get(f"eye_f32_{C}", np.eye(C, dtype=np.float32))
    zero_f = consts.f32(0.0, "f32_zero")
    c_C = consts.i64([C])
    c_zeros6 = consts.i64([0] * 6, "i64_zeros6")
    c_zeros5 = consts.i64([0] * 5, "i64_zeros5")
    c_0 = consts.i64([0])
    c_m1 = consts.i64([-1])
    c_m2 = consts.i64([-2])
    c_2 = consts.i64([2])
    c_3 = consts.i64([3])
    c_Cm1 = consts.i64([C - 1])
    axis_last = consts.get("i64_axis_m1_scalar", np.array(-1, dtype=np.int64))

    # ---- sequence length and padding (tiny int64 shape math) ----
    T = b.op("Shape", [q], name="T", start=2, end=3)              # [1]
    r = b.op("Mod", [T, c_C], name="T_mod")
    pad = b.op("Mod", [b.op("Sub", [c_C, r]), c_C], name="pad")    # [1]
    Np = b.op("Div", [b.op("Add", [T, pad]), c_C], name="n_chunks")
    M = b.op("Squeeze", [Np, c_0], name="trip_count")             # scalar
    pads4 = b.op("Concat", [c_zeros6, pad, c_0], name="pads4", axis=0)   # [0,0,0,0,0,0,pad,0]
    pads3 = b.op("Concat", [c_zeros5, pad], name="pads3", axis=0)        # [0,0,0,0,0,pad]

    def chunk4(x, D, nm):
        xp = b.op("Pad", [x, pads4], name=f"{nm}_pad")
        return b.op("Reshape", [xp, consts.i64([0, 0, -1, C, D])], name=f"{nm}_5d")

    def chunk3(x, nm):
        xp = b.op("Pad", [x, pads3], name=f"{nm}_pad")
        return b.op("Reshape", [xp, consts.i64([0, 0, -1, C])], name=f"{nm}_4d")

    q5 = chunk4(q, Dk, "q")          # [B,H,N,C,Dk]
    k5 = chunk4(k, Dk, "k")
    v5 = chunk4(v, Dv, "v")          # [B,H,N,C,Dv]
    be4 = chunk3(beta, "beta")       # [B,H,N,C]
    g4 = chunk3(g, "g")

    G = b.op("CumSum", [g4, axis_last], name="G")                  # [B,H,N,C]
    diff = b.op("Sub", [b.op("Unsqueeze", [G, c_m1]), b.op("Unsqueeze", [G, c_m2])], name="G_diff")
    diff_m = b.op("Where", [mask_incl, diff, zero_f], name="G_diff_masked")
    D = b.op("Mul", [b.op("Exp", [diff_m]), mask_incl_f], name="decay_incl")   # [..,C,C]
    D_strict = b.op("Mul", [D, mask_strict_f], name="decay_strict")

    be_u = b.op("Unsqueeze", [be4, c_m1])
    kb = b.op("Mul", [k5, be_u], name="k_beta")
    vb = b.op("Mul", [v5, be_u], name="v_beta")
    kT = b.op("Transpose", [k5], name="k_T", perm=[0, 1, 2, 4, 3])   # [B,H,N,Dk,C]

    # T = (I + A)^-1 by recursive block doubling (stable block forward substitution):
    # with T_s the block-diagonal inverse for block size s (T_1 = I),
    #   T_2s = T_s - T_s (A * M_s) T_s,
    # where M_s keeps the lower-left s x s block of each 2s x 2s diagonal block.
    steps = int(np.log2(C))
    assert 2 ** steps == C, "chunk size must be a power of two"
    A = b.op("Mul", [b.op("MatMul", [kb, kT], name="kbk"), D_strict], name="A")
    idx = np.arange(C)
    Tinv = None
    for lvl in range(steps):
        s_ = 2 ** lvl
        m = ((idx[:, None] // (2 * s_) == idx[None, :] // (2 * s_))
             & ((idx[:, None] // s_) % 2 == 1) & ((idx[None, :] // s_) % 2 == 0)).astype(np.float32)
        Am = b.op("Mul", [A, consts.get(f"block_mask_{C}_{s_}", m)], name=f"A_blk{s_}")
        if Tinv is None:  # T_1 = I  ->  T_2 = I - A_blk1
            Tinv = b.op("Sub", [eye, Am], name="Tinv2")
        else:
            Tinv = b.op("Sub", [Tinv, b.op("MatMul", [b.op("MatMul", [Tinv, Am]), Tinv])],
                        name=f"Tinv{2 * s_}")

    eG_u = b.op("Unsqueeze", [b.op("Exp", [G]), c_m1], name="expG")
    W = b.op("MatMul", [Tinv, b.op("Mul", [kb, eG_u])], name="W")   # [B,H,N,C,Dk]
    U = b.op("MatMul", [Tinv, vb], name="U")                        # [B,H,N,C,Dv]
    Qd = b.op("Mul", [q5, eG_u], name="Qd")
    Pm = b.op("Mul", [b.op("MatMul", [q5, kT], name="qk"), D], name="P")   # [B,H,N,C,C]
    Glast = b.op("Slice", [G, c_Cm1, c_C, c_3], name="G_last")             # [B,H,N,1]
    a5 = b.op("Unsqueeze", [b.op("Exp", [Glast]), c_m1], name="a")         # [B,H,N,1,1]
    Kd = b.op("Mul", [k5, b.op("Unsqueeze", [b.op("Exp", [b.op("Sub", [Glast, G])]), c_m1])], name="Kd")
    KdT = b.op("Transpose", [Kd], name="Kd_T", perm=[0, 1, 2, 4, 3])        # [B,H,N,Dk,C]

    # ---- Loop body: sequential inter-chunk state recurrence ----
    lb = Builder(f"{prefix}/loop_body")
    it, cond_in, S_in = f"{prefix}/lb/iter", f"{prefix}/lb/cond_in", f"{prefix}/lb/S_in"
    Wi = lb.op("Gather", [W, it], name="W_i", axis=2)          # [B,H,C,Dk]
    Ui = lb.op("Gather", [U, it], name="U_i", axis=2)          # [B,H,C,Dv]
    KdTi = lb.op("Gather", [KdT, it], name="KdT_i", axis=2)    # [B,H,Dk,C]
    ai = lb.op("Gather", [a5, it], name="a_i", axis=2)         # [B,H,1,1]
    vnew = lb.op("Sub", [Ui, lb.op("MatMul", [Wi, S_in])], name="v_new",
                 outputs=[f"{prefix}/lb/v_new"])
    lb.op("Add", [lb.op("Mul", [ai, S_in]), lb.op("MatMul", [KdTi, vnew])], name="S_next",
          outputs=[f"{prefix}/lb/S_out"])
    lb.op("Identity", [cond_in], outputs=[f"{prefix}/lb/cond_out"])
    lb.op("Identity", [S_in], outputs=[f"{prefix}/lb/S_prev"])
    fl = TensorProto.FLOAT
    body = helper.make_graph(
        lb.nodes, f"{prefix}/loop_body",
        [helper.make_tensor_value_info(it, TensorProto.INT64, []),
         helper.make_tensor_value_info(cond_in, TensorProto.BOOL, []),
         helper.make_tensor_value_info(S_in, fl, [None, H, Dk, Dv])],
        [helper.make_tensor_value_info(f"{prefix}/lb/cond_out", TensorProto.BOOL, []),
         helper.make_tensor_value_info(f"{prefix}/lb/S_out", fl, [None, H, Dk, Dv]),
         helper.make_tensor_value_info(f"{prefix}/lb/v_new", fl, [None, H, C, Dv]),
         helper.make_tensor_value_info(f"{prefix}/lb/S_prev", fl, [None, H, Dk, Dv])],
    )
    vnew_all, sprev_all = f"{prefix}/vnew_all", f"{prefix}/sprev_all"
    b.op("Loop", [M, "", S0], name="chunk_loop", outputs=[S_final, vnew_all, sprev_all], body=body)

    vn = b.op("Transpose", [vnew_all], name="vnew_bhn", perm=[1, 2, 0, 3, 4])    # [B,H,N,C,Dv]
    sp = b.op("Transpose", [sprev_all], name="sprev_bhn", perm=[1, 2, 0, 3, 4])  # [B,H,N,Dk,Dv]
    out5 = b.op("Add", [b.op("MatMul", [Qd, sp], name="o_inter"),
                        b.op("MatMul", [Pm, vn], name="o_intra")], name="o")
    out4 = b.op("Reshape", [out5, consts.i64([0, 0, -1, Dv])], name="o_4d")
    b.op("Slice", [out4, c_0, T, c_2], name="o_unpad", outputs=[Y])
    return b.nodes


# --------------------------------------------------------------------------
# LinearAttention replacement
# --------------------------------------------------------------------------
def build_linear_attention(prefix, scan, H, Dk, Dv, consts: Consts):
    S0, q, k, v, beta, g = scan.input
    S_final, Y = scan.output
    b = Builder(prefix)
    flat = consts.i64([0, 0, -1])

    def pack(x, nm):  # [B,H,T,D] -> [B,T,H*D]
        return b.op("Reshape", [b.op("Transpose", [x], name=f"{nm}_bthd", perm=[0, 2, 1, 3]), flat],
                    name=f"{nm}_packed")

    qp, kp, vp = pack(q, "q"), pack(k, "k"), pack(v, "v")
    bt = b.op("Transpose", [beta], name="beta_bth", perm=[0, 2, 1])
    gt = b.op("Transpose", [g], name="g_bth", perm=[0, 2, 1])
    o = b.op("LinearAttention", [qp, kp, vp, S0, gt, bt], name="linear_attention",
             outputs=[f"{prefix}/la_out", S_final], domain="com.microsoft",
             update_rule="gated_delta", q_num_heads=H, kv_num_heads=H, scale=1.0)[0]
    o4 = b.op("Reshape", [o, consts.i64([0, 0, H, Dv])], name="o_bthd")
    b.op("Transpose", [o4], name="o_bhtd", perm=[0, 2, 1, 3], outputs=[Y])
    return b.nodes


# --------------------------------------------------------------------------
# rewrite driver
# --------------------------------------------------------------------------
def rewrite(in_path, out_path, mode="chunked", chunk=64, copy_data="hardlink"):
    model = onnx.load(in_path, load_external_data=False)
    graph = model.graph
    consts = Consts(graph)
    n_rewritten = 0
    for if_node, else_g, scan in list(find_gdn_scans(graph)):
        check_scan_is_gated_delta(scan)
        dims = static_dims(graph, scan.input[0])
        if not dims or None in dims[1:]:
            raise SystemExit(f"{scan.name}: need static [B,H,Dk,Dv] dims for {scan.input[0]}, got {dims}")
        _, H, Dk, Dv = dims
        prefix = scan.name.rsplit("/", 1)[0] + "/chunked" if mode == "chunked" else scan.name + "_la"
        if mode == "chunked":
            new_nodes = build_chunked(prefix, scan, H, Dk, Dv, chunk, consts)
        else:
            new_nodes = build_linear_attention(prefix, scan, H, Dk, Dv, consts)
        nodes = list(else_g.node)
        idx = next(i for i, n in enumerate(nodes) if n.name == scan.name)
        nodes[idx:idx + 1] = new_nodes
        del else_g.node[:]
        else_g.node.extend(nodes)
        n_rewritten += 1
        print(f"  {if_node.name}: H={H} Dk={Dk} Dv={Dv} -> {len(new_nodes)} nodes")
    if n_rewritten == 0:
        raise SystemExit("no GDN Scan nodes found")
    if mode == "linear_attention" and not any(o.domain == "com.microsoft" for o in model.opset_import):
        model.opset_import.append(helper.make_opsetid("com.microsoft", 1))

    # external data: reuse the original blob(s) under the new basename. Big
    # graphs split their weights over <name>.onnx_data, <name>.onnx_data_1, ...
    # (transformers.js `use_external_data_format: N`); keep each file's suffix.
    in_dir, out_dir = os.path.dirname(os.path.abspath(in_path)), os.path.dirname(os.path.abspath(out_path))
    os.makedirs(out_dir, exist_ok=True)
    in_base, out_base = os.path.basename(in_path) + "_data", os.path.basename(out_path) + "_data"
    moves = {}
    for t in graph.initializer:
        for e in t.external_data:
            if e.key == "location":
                if not e.value.startswith(in_base):
                    raise SystemExit(f"unexpected external data file {e.value} (expected {in_base}*)")
                moves[e.value] = out_base + e.value[len(in_base):]
                e.value = moves[e.value]
    for old, new_loc in moves.items():
        src, dst = os.path.join(in_dir, old), os.path.join(out_dir, new_loc)
        if os.path.abspath(src) == os.path.abspath(dst):
            continue
        if os.path.exists(dst):
            os.remove(dst)
        if copy_data == "hardlink":
            try:
                os.link(src, dst)
            except OSError:
                shutil.copyfile(src, dst)
        else:
            shutil.copyfile(src, dst)
    onnx.save(model, out_path)
    print(f"rewrote {n_rewritten} GDN prefill Scans ({mode}) -> {out_path}")
    return n_rewritten


# --------------------------------------------------------------------------
# verification
# --------------------------------------------------------------------------
def _session(path, threads=None):
    import onnxruntime as ort
    so = ort.SessionOptions()
    so.log_severity_level = 3
    if threads:
        so.intra_op_num_threads = threads
    return ort.InferenceSession(path, so, providers=["CPUExecutionProvider"])


def _feeds_template(sess):
    return {i.name: i for i in sess.get_inputs()}


def _empty_state(sess, batch=1):
    feeds = {}
    for i in sess.get_inputs():
        if i.name.startswith("past_"):
            shape = [batch if d == "batch_size" else (0 if isinstance(d, str) else d) for d in i.shape]
            feeds[i.name] = np.zeros(shape, dtype=np.float32)
    return feeds


def _present_to_past(names, outs):
    st = {}
    for n, o in zip(names, outs):
        if n.startswith("present_"):          # present_conv.N / present_recurrent.N
            st["past_" + n[len("present_"):]] = o
        elif n.startswith("present."):        # present.N.key / present.N.value
            st["past_key_values." + n[len("present."):]] = o
    return st


def _run(sess, emb, past_len, state):
    T = emb.shape[1]
    feeds = dict(state)
    feeds["inputs_embeds"] = emb.astype(np.float32)
    feeds["attention_mask"] = np.ones((1, past_len + T), dtype=np.int64)
    pos = np.arange(past_len, past_len + T, dtype=np.int64)
    feeds["position_ids"] = np.broadcast_to(pos, (3, 1, T)).copy()
    names = [o.name for o in sess.get_outputs()]
    outs = sess.run(None, feeds)
    return names, outs


def _cmp(names, a, b, label, report):
    worst = {}
    for n, x, y in zip(names, a, b):
        if x.size == 0:
            continue
        d = np.abs(x.astype(np.float64) - y.astype(np.float64))
        rel = d.max() / (np.abs(x).max() + 1e-12)
        key = "logits" if n == "logits" else ("present_recurrent" if "recurrent" in n
                                             else "present_conv" if "conv" in n else "present_kv")
        cur = worst.get(key, (-1.0, 0.0, ""))
        if d.max() > cur[0]:
            worst[key] = (float(d.max()), float(rel), n)
    la, lb = a[names.index("logits")], b[names.index("logits")]
    argmax_match = float(np.mean(la.argmax(-1) == lb.argmax(-1)))
    line = f"{label:<34} argmax_match={argmax_match:.4f} " + " ".join(
        f"{k}: abs={v[0]:.2e} rel={v[1]:.2e}" for k, v in sorted(worst.items()))
    print(line)
    report.append(line)
    return argmax_match


def _embeddings(embed_path, T, rng):
    if embed_path and os.path.exists(embed_path):
        s = _session(embed_path)
        ids = rng.integers(0, 150000, size=(1, T), dtype=np.int64)
        return s.run(None, {s.get_inputs()[0].name: ids})[0]
    return rng.normal(0, 0.02, size=(1, T, 1024)).astype(np.float32)


def micro_check(chunk=64, H=4, Dk=32, Dv=48, T=300, seed=0):
    """Op-level check of the chunked replacement against a float64 recurrence, including
    adversarial inputs (beta ~ 1, strongly correlated keys, weak decay)."""
    import onnxruntime as ort  # noqa: F401
    rng = np.random.default_rng(seed)
    g = helper.make_graph([], "micro", [], [])
    consts = Consts(g)
    fl = TensorProto.FLOAT
    names = ["S0", "q", "k", "v", "beta", "g"]
    scan = helper.make_node("Scan", names, ["S_fin", "Y"], name="micro/Scan")
    g.node.extend(build_chunked("micro", scan, H, Dk, Dv, chunk, consts))
    g.input.extend([
        helper.make_tensor_value_info("S0", fl, [None, H, Dk, Dv]),
        helper.make_tensor_value_info("q", fl, [None, H, None, Dk]),
        helper.make_tensor_value_info("k", fl, [None, H, None, Dk]),
        helper.make_tensor_value_info("v", fl, [None, H, None, Dv]),
        helper.make_tensor_value_info("beta", fl, [None, H, None]),
        helper.make_tensor_value_info("g", fl, [None, H, None])])
    g.output.extend([helper.make_tensor_value_info("S_fin", fl, None),
                     helper.make_tensor_value_info("Y", fl, None)])
    m = helper.make_model(g, opset_imports=[helper.make_opsetid("", 21)])
    sess = _session(m.SerializeToString())

    def ref(S, q, k, v, beta, gg):
        S = S.astype(np.float64).copy()
        Y = np.zeros(q.shape[:3] + (Dv,))
        for t in range(q.shape[2]):
            S *= np.exp(gg[:, :, t])[..., None, None]
            kv = np.einsum("bhkv,bhk->bhv", S, k[:, :, t])
            delta = beta[:, :, t][..., None] * (v[:, :, t] - kv)
            S += np.einsum("bhk,bhv->bhkv", k[:, :, t], delta)
            Y[:, :, t] = np.einsum("bhkv,bhk->bhv", S, q[:, :, t])
        return S, Y

    def l2(x):
        return x / np.sqrt((x * x).sum(-1, keepdims=True) + 1e-6)

    results = []
    for case in ("random", "adversarial"):
        for TT in (1, 63, 64, 65, T):
            q = l2(rng.normal(size=(1, H, TT, Dk))) * Dk ** -0.5
            if case == "random":
                k = l2(rng.normal(size=(1, H, TT, Dk)))
                beta = 1 / (1 + np.exp(-rng.normal(size=(1, H, TT))))
                gg = -np.log1p(np.exp(rng.normal(size=(1, H, TT)))) * 0.5
            else:  # keys nearly collinear, beta ~ 1, almost no decay
                base = rng.normal(size=(1, H, 1, Dk))
                k = l2(base + 0.15 * rng.normal(size=(1, H, TT, Dk)))
                beta = np.full((1, H, TT), 0.999)
                gg = np.full((1, H, TT), -1e-4)
            v = rng.normal(size=(1, H, TT, Dv))
            S0 = rng.normal(size=(1, H, Dk, Dv)) * 0.5
            feeds = dict(S0=S0, q=q, k=k, v=v, beta=beta, g=gg)
            feeds = {n: x.astype(np.float32) for n, x in feeds.items()}
            Sf, Yo = sess.run(None, feeds)
            Sr, Yr = ref(*[feeds[n].astype(np.float64) for n in names])
            eS = np.abs(Sf - Sr).max() / (np.abs(Sr).max() + 1e-12)
            eY = np.abs(Yo - Yr).max() / (np.abs(Yr).max() + 1e-12)
            results.append((case, TT, eS, eY))
            print(f"  micro {case:<11} T={TT:<4} state rel={eS:.2e} out rel={eY:.2e}")
    return results


def verify(orig_path, new_path, lengths, embed_path, decode_steps=3, seed=1234):
    report = []
    print("== micro op-level check vs float64 recurrence")
    micro_check()
    print("== full decoder: original vs rewritten (onnxruntime CPU)")
    so, sn = _session(orig_path), _session(new_path)
    rng = np.random.default_rng(seed)
    ok = True
    for T in lengths:
        emb = _embeddings(embed_path, T, rng)
        names, a = _run(so, emb, 0, _empty_state(so))
        _, b = _run(sn, emb, 0, _empty_state(sn))
        ok &= _cmp(names, a, b, f"prefill T={T}", report) == 1.0
        if T in (lengths[-1], 200):
            # decode steps from each model's own state
            st_a, st_b, past = _present_to_past(names, a), _present_to_past(names, b), T
            for s in range(decode_steps):
                e1 = _embeddings(embed_path, 1, rng)
                names, a2 = _run(so, e1, past, st_a)
                _, b2 = _run(sn, e1, past, st_b)
                ok &= _cmp(names, a2, b2, f"  decode step {s + 1} after T={T}", report) == 1.0
                st_a, st_b, past = _present_to_past(names, a2), _present_to_past(names, b2), past + 1
            # continued prefill with non-zero incoming states (identical states fed to both)
            e2 = _embeddings(embed_path, 37, rng)
            names, a3 = _run(so, e2, past, st_a)
            _, b3 = _run(sn, e2, past, st_a)
            ok &= _cmp(names, a3, b3, f"  continued prefill +37 (past={past})", report) == 1.0
        del a, b
    return ok, report


def bench(orig_path, new_path, T, embed_path, reps=2):
    rng = np.random.default_rng(7)
    emb = _embeddings(embed_path, T, rng)
    out = {}
    for label, p in (("original", orig_path), ("rewritten", new_path)):
        s = _session(p)
        _run(s, emb[:, :65], 0, _empty_state(s))  # warmup
        ts = []
        for _ in range(reps):
            t0 = time.perf_counter()
            _run(s, emb, 0, _empty_state(s))
            ts.append(time.perf_counter() - t0)
        out[label] = min(ts)
        print(f"  {label:<10} prefill T={T}: {min(ts):.2f} s (best of {reps})")
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("input")
    ap.add_argument("output")
    ap.add_argument("--mode", choices=["chunked", "linear_attention"], default="chunked")
    ap.add_argument("--chunk", type=int, default=64)
    ap.add_argument("--copy-data", choices=["hardlink", "copy"], default="hardlink")
    ap.add_argument("--verify", action="store_true")
    ap.add_argument("--verify-lengths", default="1,37,64,200,1100")
    ap.add_argument("--bench", type=int, default=0, help="also time prefill at this many tokens")
    ap.add_argument("--embed", default=None, help="embed_tokens model for realistic inputs "
                    "(default: sibling embed_tokens*.onnx if present)")
    ap.add_argument("--skip-rewrite", action="store_true", help="only verify/bench an existing output")
    args = ap.parse_args(argv)

    if not args.skip_rewrite:
        rewrite(args.input, args.output, args.mode, args.chunk, args.copy_data)
    embed = args.embed
    if embed is None:
        d = os.path.dirname(os.path.abspath(args.input))
        cands = sorted(f for f in os.listdir(d) if f.startswith("embed_tokens") and f.endswith(".onnx"))
        embed = os.path.join(d, cands[0]) if cands else None
    if args.verify:
        lengths = [int(x) for x in args.verify_lengths.split(",")]
        ok, _ = verify(args.input, args.output, lengths, embed)
        print("VERIFY", "PASS (argmax identical everywhere)" if ok else "FAIL (argmax mismatch)")
        if not ok:
            sys.exit(1)
    if args.bench:
        bench(args.input, args.output, args.bench, embed)


if __name__ == "__main__":
    main()
