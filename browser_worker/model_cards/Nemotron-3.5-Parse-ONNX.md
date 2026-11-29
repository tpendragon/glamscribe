---
license: other
license_name: openmdw-1.1
base_model: nvidia/Nemotron-3.5-Parse
library_name: onnxruntime-web
pipeline_tag: image-text-to-text
tags:
- ocr
- onnx
- webgpu
---

# NVIDIA Nemotron 3.5 Parse, ONNX (q4) for onnxruntime-web

A 4-bit ONNX build of [nvidia/Nemotron-3.5-Parse](https://huggingface.co/nvidia/Nemotron-3.5-Parse) for running in a web browser on WebGPU. We use it in a volunteer OCR project, where people read pages of digitised library collections in their own browsers.

**Not an official release** of the original authors; all credit for the model goes to them. Report problems with this conversion here, not to them.

## How it was made

A hand-written export (transformers.js has no class for `RadioMBartPrefixForCausalLM`) in three graphs: `vision_encoder` (C-RADIOv4 encoder + neck; attention split per head so WebGPU doesn't need one huge buffer), `embed_tokens`, and `decoder_model_merged` (10-layer mBART prefix decoder with KV cache; the causal mask is an input, `attention_bias`). Quantized to 4-bit (MatMulNBits, block 32); `vision_encoder_q8` is an 8-bit alternative. Preprocessing (fit to 2048×1664, 16 px patches, position-grid resampling) and the greedy loop are in the runner, not the graphs.

## Running it

Run with onnxruntime-web 1.31 on WebGPU; the runner we use (`nemotron.js`) does preprocessing, the prompt (`</s><s><predict_bbox><predict_classes><output_markdown><predict_text_in_pic>`) and greedy decoding. Output is Nemotron Parse's tagged blocks (`<x_..><y_..>text<x_..><y_..><class_..>`).

Size: ~880 MB download (q4; the q4 vision encoder is 555 MB, larger than the 492 MB q8 one), ~3 GB peak memory; 50–58 tokens/s on an Apple M-series GPU.

## Licence

Licensed under the OpenMDW License 1.1, like the original model by NVIDIA; `LICENSE`, `THIRD_PARTY_NOTICES.md` and `TOKENIZER_ATTRIBUTION.md` are NVIDIA's and ship unchanged. Changes made: format conversion to ONNX and 4-bit weight quantization; no retraining.
