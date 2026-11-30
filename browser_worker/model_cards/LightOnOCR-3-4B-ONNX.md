---
license: apache-2.0
base_model: lightonai/LightOnOCR-3-4B
library_name: transformers.js
pipeline_tag: image-text-to-text
tags:
- ocr
- onnx
- webgpu
---

# LightOnOCR-3 4B, ONNX (q4) for transformers.js

A 4-bit ONNX build of [lightonai/LightOnOCR-3-4B](https://huggingface.co/lightonai/LightOnOCR-3-4B) for running in a web browser on WebGPU. We use it in a volunteer OCR project, where people read pages of digitised library collections in their own browsers.

**Not an official release** of the original authors; all credit for the model goes to them. Report problems with this conversion here, not to them.

## How it was made

LightOnOCR-3-4B's weights swapped into onnx-community's Qwen3.5-4B ONNX graphs (the same dimensions), quantized to 4-bit (MatMulNBits, block 32). The linear-attention prefill uses the fused `com.microsoft.LinearAttention` op so WebGPU runs it. The decoder's weights are split over `decoder_model_merged_q4.onnx_data` and `_data_1` (browsers can't take one buffer over 2 GB): load with `use_external_data_format: { decoder_model_merged: 2, embed_tokens: 1, vision_encoder: 1 }`.

The decoder returns logits for the **last position only** (`[batch, 1, vocab]`): a `Slice` sits in front of `lm_head`. Greedy generation only reads the last position, and returning the whole prompt's logits made the browser hold a buffer of prompt length × vocabulary in fp32 during prefill. Output is identical; weights are unchanged.

## Running it

```js
const model = await AutoModelForImageTextToText.from_pretrained("tpendragon/LightOnOCR-3-4B-ONNX", {
  device: "webgpu", dtype: "q4",
  use_external_data_format: { decoder_model_merged: 2, embed_tokens: 1, vision_encoder: 1 },
});
```

Size: ~3.3 GB download, ~12 GB peak memory in Chrome on WebGPU for a page at 1024 px.

## Licence

Licensed under Apache-2.0, like the original model by LightOn.
