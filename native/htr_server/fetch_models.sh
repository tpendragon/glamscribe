#!/usr/bin/env bash
# Download the Kraken models used by app.py into ./models (md5-verified, idempotent).
# Usage: ./fetch_models.sh [all|core]   (core = segmenter + CATMuS + Hebrew + Greek; default: all)
# Zenodo models are md5-checked; Hugging Face models (pinned revision) are sha256-checked.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p models
WHICH="${1:-all}"

# local_name  zenodo_record  remote_file  md5  tier
MODELS=(
  "blla-general-2026.mlmodel     22879549 blla.mlmodel                                   f3d933d00dba8b47bbc2f11804cd32f0 core"
  "catmus-medieval-1.6.2.mlmodel 21488839 catmus-medieval-1.6.0.mlmodel                  326a6ea675661ec9ce0bb6b1958de495 core"
  "biblia-hebrew-01.mlmodel      5468286  BiblIA_01.mlmodel                              f5674150b558844d690466cc5d7357c7 core"
  "greek-minuscule-s9-12.mlmodel 15838142 greek_minuscule_s9-12_NFC.mlmodel              238dc9e0c1fb498cb4ceb410d28988e1 core"
  "catmus-medieval-1.5.0.mlmodel 12743230 catmus-medieval.mlmodel                        02bb2e4e5bc681c11579a860c40dc5a4 extra"
  "tridis-medieval.mlmodel       10788591 Tridis_Medieval_EarlyModern.mlmodel            f38d08c1dc6ec5d618861266e1f98c66 extra"
  "worms-latin-expanded.mlmodel  13736584 bdd-wormser-scriptorium-expanded-0.1.mlmodel   e3e3ba1dca7f65c6685cdd8f47d73be9 extra"
  "meleagre-greek.mlmodel        10932751 meleagre-NFD-finetuned.mlmodel                 4432cb3ae5ceecb5831feef6fe5ba24e extra"
  "cllg-greek-print.safetensors  23999544 CLLG%20-%203.safetensors                       71908e318598a1112eee8084f08e379c extra"
  "ppocrv6-medium.safetensors    21788410 medium.safetensors                             e3411a453ce3b9e9efae3f8631d85762 extra"
)

md5of() { md5 -q "$1" 2>/dev/null || md5sum "$1" | cut -d' ' -f1; }

for row in "${MODELS[@]}"; do
  read -r name rec remote sum tier <<<"$row"
  [[ "$WHICH" == core && "$tier" != core ]] && continue
  dest="models/$name"
  if [[ -f "$dest" && "$(md5of "$dest")" == "$sum" ]]; then echo "ok   $name"; continue; fi
  echo "get  $name  (zenodo record $rec)"
  curl -fL --retry 3 -o "$dest.part" "https://zenodo.org/records/$rec/files/$remote?download=1"
  got="$(md5of "$dest.part")"
  if [[ "$got" != "$sum" ]]; then echo "md5 mismatch for $name: $got" >&2; rm -f "$dest.part"; exit 1; fi
  mv "$dest.part" "$dest"
done

# Hugging Face models: local_name  repo  revision  remote_file  sha256  tier
HF_MODELS=(
  "genizah-ktivseg-e10.safetensors isaacmg/kraken-genizah-segmenter 0f58d3f88bd0c5a17a493ebd1dde2ba3712952ae ktivseg_e10.safetensors c4d29e841c2f1dbf9f712031c6b8cb839d4bfe363fb473e82c0dca4e40546488 extra"
)

sha256of() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1 || sha256sum "$1" | cut -d' ' -f1; }

for row in "${HF_MODELS[@]}"; do
  read -r name repo rev remote sum tier <<<"$row"
  [[ "$WHICH" == core && "$tier" != core ]] && continue
  dest="models/$name"
  if [[ -f "$dest" && "$(sha256of "$dest")" == "$sum" ]]; then echo "ok   $name"; continue; fi
  echo "get  $name  (huggingface $repo@${rev:0:7})"
  curl -fL --retry 3 -o "$dest.part" "https://huggingface.co/$repo/resolve/$rev/$remote"
  got="$(sha256of "$dest.part")"
  if [[ "$got" != "$sum" ]]; then echo "sha256 mismatch for $name: $got" >&2; rm -f "$dest.part"; exit 1; fi
  mv "$dest.part" "$dest"
done
