---
license: openrail
base_model: datalab-to/chandra-ocr-2
library_name: transformers.js
pipeline_tag: image-text-to-text
tags:
- ocr
- onnx
- webgpu
---

# Chandra OCR 2, ONNX (q4) for transformers.js

A 4-bit ONNX build of [datalab-to/chandra-ocr-2](https://huggingface.co/datalab-to/chandra-ocr-2) for running in a web browser on WebGPU. We use it in a volunteer OCR project, where people read pages of digitised library collections in their own browsers.

**Not an official release** of the original authors; all credit for the model goes to them. Report problems with this conversion here, not to them.

## How it was made

Chandra OCR 2's weights (a Qwen3.5-4B fine-tune) swapped into onnx-community's Qwen3.5-4B ONNX graphs, quantized to 4-bit (MatMulNBits, block 32), with the fused `com.microsoft.LinearAttention` prefill. Decoder weights split over two data files, as for the 4B above. Prompt: Chandra's HTML OCR prompt; it answers in HTML.

## Running it

```js
const model = await AutoModelForImageTextToText.from_pretrained("tpendragon/chandra-ocr-2-ONNX", {
  device: "webgpu", dtype: "q4",
  use_external_data_format: { decoder_model_merged: 2, embed_tokens: 1, vision_encoder: 1 },
});
```

Size: ~3.3 GB download, ~15–19 GB peak memory (cap the page at ~1.2 MP).

## Licence

**Licence.** This is a Derivative of the Model under Datalab's modified AI PUBS OpenRAIL-M licence, included here as `LICENSE`, and is distributed under that same licence. Its use restrictions (Attachment A), including the commercial-use limits, apply to you, to anything you build on it, and to its output. Commercial licences: https://www.datalab.to/. Changes made: format conversion to ONNX and 4-bit weight quantization; no retraining.
