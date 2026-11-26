"""Merge a Genizah Qwen3-VL LoRA adapter into Qwen/Qwen3-VL-8B-Instruct (bf16), following
historical-document-analysis eval_harness/merge_ckpt_generic.py: PeftModel.merge_and_unload,
save processor, stamp the adapter's preprocessor_config.json (min/max_pixels 6.5M/7M).

usage: merge_lora.py <adapter_dir> <out_dir>
"""
import json
import shutil
import sys
from pathlib import Path

import torch
from peft import PeftModel
from transformers import AutoProcessor, Qwen3VLForConditionalGeneration

BASE = "Qwen/Qwen3-VL-8B-Instruct"
adapter, out = Path(sys.argv[1]), Path(sys.argv[2])

model = Qwen3VLForConditionalGeneration.from_pretrained(BASE, dtype=torch.bfloat16, low_cpu_mem_usage=True)
ref_lm = model.model.language_model.layers[0].self_attn.q_proj.weight.detach().clone()
ref_vis = model.model.visual.blocks[0].attn.qkv.weight.detach().clone()
model = PeftModel.from_pretrained(model, adapter)
model = model.merge_and_unload()
d_lm = (model.model.language_model.layers[0].self_attn.q_proj.weight.float() - ref_lm.float()).abs().max().item()
d_vis = (model.model.visual.blocks[0].attn.qkv.weight.float() - ref_vis.float()).abs().max().item()
print(f"max |delta| lm q_proj {d_lm:.3e}  vision qkv {d_vis:.3e}", flush=True)
assert d_lm > 0 and d_vis > 0

out.mkdir(parents=True, exist_ok=True)
model.save_pretrained(out, safe_serialization=True)
AutoProcessor.from_pretrained(BASE).save_pretrained(out)
shutil.copy2(adapter / "preprocessor_config.json", out / "preprocessor_config.json")
cfg = json.loads((out / "preprocessor_config.json").read_text())
assert cfg["min_pixels"] == 6_500_000 and cfg["max_pixels"] == 7_000_000, cfg
print("merged ->", out)
