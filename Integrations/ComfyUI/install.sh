#!/bin/bash
# Install into the local standalone instance chosen by its owner.
set -eu
root=${1:-"$HOME/ComfyUI-Installs/ComfyUI/ComfyUI"}
test -f "$root/main.py" || { echo "Pass the ComfyUI directory containing main.py" >&2; exit 1; }
rev=3d74acf9a28c67741b2f4f2ea7635f0aaf6f0268
model="$root/models/stradaxr-clip-b32/$rev"
mkdir -p "$model" "$root/custom_nodes/stradaxr_search"
for file in config.json merges.txt vocab.json tokenizer.json tokenizer_config.json special_tokens_map.json preprocessor_config.json pytorch_model.bin; do
  if [ ! -s "$model/$file" ]; then
    tmp=$(mktemp "$model/download.XXXXXX")
    if ! curl --fail --location --retry 3 --silent --show-error "https://huggingface.co/openai/clip-vit-base-patch32/resolve/$rev/$file" -o "$tmp"; then
      rm -f "$tmp"; exit 1
    fi
    if [ "$file" = pytorch_model.bin ]; then
      echo "a63082132ba4f97a80bea76823f544493bffa8082296d62d71581a4feff1576f  $tmp" | shasum -a 256 -c - || { rm -f "$tmp"; exit 1; }
    fi
    mv "$tmp" "$model/$file"
  fi
done
echo "a63082132ba4f97a80bea76823f544493bffa8082296d62d71581a4feff1576f  $model/pytorch_model.bin" | shasum -a 256 -c -
install -m 644 "$(dirname "$0")/stradaxr_search/__init__.py" "$root/custom_nodes/stradaxr_search/__init__.py"
echo "Installed the visual-search nodes. Restart this ComfyUI instance to load them."
