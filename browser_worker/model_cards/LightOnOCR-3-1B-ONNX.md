---
license: apache-2.0
base_model: lightonai/LightOnOCR-3-1B
library_name: transformers.js
pipeline_tag: image-text-to-text
tags:
- ocr
- onnx
- webgpu
---

# LightOnOCR-3 1B, ONNX (q4) for transformers.js

A 4-bit ONNX build of [lightonai/LightOnOCR-3-1B](https://huggingface.co/lightonai/LightOnOCR-3-1B) for running in a web browser on WebGPU. We use it in a volunteer OCR project, where people read pages of digitised library collections in their own browsers.

**Not an official release** of the original authors; all credit for the model goes to them. Report problems with this conversion here, not to them.

## How it was made

LightOnOCR-3-1B's weights swapped into onnx-community's LightOnOCR-2-1B-ONNX graphs (the same architecture), then quantized like onnx-community's `*_q4` files: 4-bit MatMulNBits, asymmetric, block 32; embeddings as GatherBlockQuantized.

The decoder returns logits for the **last position only** (`[batch, 1, vocab]`): a `Slice` sits in front of `lm_head`. Greedy generation only reads the last position, and returning the whole prompt's logits made the browser hold a buffer of prompt length × vocabulary in fp32 during prefill. Output is identical; weights are unchanged.

## Running it

```js
import { AutoProcessor, AutoModelForImageTextToText } from "@huggingface/transformers"; // 4.3.2
const id = "tpendragon/LightOnOCR-3-1B-ONNX";
const processor = await AutoProcessor.from_pretrained(id);
const model = await AutoModelForImageTextToText.from_pretrained(id, { device: "webgpu", dtype: "q4" });
// no text prompt: the chat template takes just the image, (image, prompt) argument order
```

Size: ~730 MB download, ~3.3 GB peak memory in Chrome on WebGPU for a page at 1540 px (it was ~10 GB before the last-token change).

## Licence

Licensed under Apache-2.0, like the original model by LightOn.
