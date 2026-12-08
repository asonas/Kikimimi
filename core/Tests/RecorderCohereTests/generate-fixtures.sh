#!/bin/bash
set -euo pipefail

# Cuts the mel filterbank and the STFT window out of Cohere's original Nano checkpoint, as NeMo stored them (bf16), with
# range requests against the pinned revision. The reference feature extractor computes the same filterbank in float32,
# so these are the expected values at bf16 precision. Nothing downloaded is executed; only the header is parsed, by jq.
url="https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/resolve/5c711e69110b7a9759876fe2e1ad4d831ab7bdc8/model.safetensors"
fixture_dir="$(dirname "$0")/Fixtures"
scratch="$(mktemp -d)"
trap 'command rm -rf "$scratch"' EXIT
mkdir -p "$fixture_dir"

fetch() { ax "$url" -H "Range: bytes=$1-$2" -o "$3" >/dev/null; }

fetch 0 7 "$scratch/length"
header_length=$(od -An -t u8 -N 8 "$scratch/length" | tr -d ' ')
fetch 8 $((8 + header_length - 1)) "$scratch/header.json"
data_start=$((8 + header_length))

cut_tensor() {
    local name=$1 shape=$2 output=$3
    [[ "$(jq -c --arg n "$name" '.[$n] | [.dtype, .shape]' "$scratch/header.json")" == "[\"BF16\",$shape]" ]]
    local begin end
    begin=$(jq --arg n "$name" '.[$n].data_offsets[0]' "$scratch/header.json")
    end=$(jq --arg n "$name" '.[$n].data_offsets[1]' "$scratch/header.json")
    fetch $((data_start + begin)) $((data_start + end - 1)) "$output"
    [[ $(wc -c < "$output") -eq $((end - begin)) ]]
}

cut_tensor preprocessor.featurizer.fb '[1,128,257]' "$fixture_dir/mel-filterbank-128x257.bf16"
cut_tensor preprocessor.featurizer.window '[400]' "$fixture_dir/stft-window-400.bf16"
