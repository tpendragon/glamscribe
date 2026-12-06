// Bench-only models for bench/bench_ocr.html, merged into ocr.js's MODELS
// there. None of these is routed (GlamScribe.Models.browser_pipelines/0), so
// the volunteer worker doesn't offer them; same fields as ocr.js's MODELS.
export const BENCH_MODELS = {
  // Chandra 2 with its image encoder's cross-image attention mask removed
  // (one image a read): local only, models/tpendragon/chandra-nomask
  "tpendragon/chandra-nomask": {
    prompt: null, imageFirst: false, pipeline: "bench-chandra-nomask", dtype: { webgpu: "q4", wasm: "q4" },
    maxNewTokens: 4096, dry: { multiplier: 0.8, allowedLength: 8 },
    externalData: { decoder_model_merged: 2, embed_tokens: 1, vision_encoder: 1 },
    label: "Chandra 2, encoder without the image mask (bench only)",
  },
  "onnx-community/GLM-OCR-ONNX": {
    prompt: "Text Recognition:", imageFirst: false,
    pipeline: "browser-glm", dtype: { webgpu: "q4f16", wasm: "q4" },
    label: "GLM-OCR 0.9B (650 MB download, ~3 GB memory)",
  },
  // onnx-community's own Qwen3.5-0.8B build, to compare speed with our
  // exports of the same architecture.
  "onnx-community/Qwen3.5-0.8B-ONNX": {
    prompt: "Transcribe the text in this image.", imageFirst: false,
    pipeline: "bench-qwen35-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "Qwen3.5 0.8B (benchmark only)",
  },
  // Our q4 export of LightOnOCR-3-0.8B onto onnx-community's Qwen3.5-0.8B
  // graphs (model_server/scripts/export_lighton3_onnx.py, preset 0.8b).
  // Qwen-style processor: (text, image).
  "tpendragon/LightOnOCR-3-0.8B-ONNX": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-3 0.8B (smaller)",
  },
  // The 0.8B with its linear-attention prefill rewritten so WebGPU can run it
  // (model_server/scripts/chunk_gdn_prefill.py): chunked matmuls, or the fused
  // com.microsoft.LinearAttention op. Benchmark only.
  "tpendragon/LightOnOCR-3-0.8B-ONNX-chunked": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-3 0.8B (chunked prefill)",
  },
  "tpendragon/LightOnOCR-3-0.8B-ONNX-linattn": {
    prompt: "", imageFirst: false,
    pipeline: "browser-lighton3-08b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-3 0.8B (LinearAttention prefill)",
  },
  "onnx-community/LightOnOCR-2-1B-ONNX": {
    prompt: "", imageFirst: true, // LightOnOCR wants no text prompt
    pipeline: "browser-lighton1b", dtype: { webgpu: "q4", wasm: "q4" },
    label: "LightOnOCR-2 1B (more accurate; ~7 GB memory)",
  },
};
