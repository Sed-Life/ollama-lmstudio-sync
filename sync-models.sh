#!/usr/bin/env bash
set -euo pipefail

# Share GGUF models between Ollama and LM Studio on macOS and Linux.
# - ollama-to-lmstudio: Creates a hardlink (0 extra disk space) in LM Studio's models folder.
# - lmstudio-to-ollama: Imports LM Studio .gguf files into Ollama using `ollama create`.

DIRECTION="${1:-}"
if [[ "$DIRECTION" != "ollama-to-lmstudio" && "$DIRECTION" != "lmstudio-to-ollama" ]]; then
  echo "Usage: $0 <ollama-to-lmstudio | lmstudio-to-ollama>"
  exit 1
fi

OLLAMA_MODELS_DIR="${OLLAMA_MODELS:-$HOME/.ollama/models}"

# LM Studio uses ~/.lmstudio/models on newer versions and ~/.cache/lm-studio/models on older Linux builds
if [[ -d "$HOME/.lmstudio/models" ]]; then
  LMSTUDIO_MODELS_DIR="$HOME/.lmstudio/models"
elif [[ -d "$HOME/.cache/lm-studio/models" ]]; then
  LMSTUDIO_MODELS_DIR="$HOME/.cache/lm-studio/models"
else
  LMSTUDIO_MODELS_DIR="$HOME/.lmstudio/models"
fi

if [[ "$DIRECTION" == "ollama-to-lmstudio" ]]; then
  MANIFEST_ROOT="$OLLAMA_MODELS_DIR/manifests"
  BLOBS_DIR="$OLLAMA_MODELS_DIR/blobs"
  TARGET_ROOT="$LMSTUDIO_MODELS_DIR/ollama-linked"

  if [[ ! -d "$MANIFEST_ROOT" ]]; then
    echo "Error: Ollama manifests directory not found at $MANIFEST_ROOT" >&2
    exit 1
  fi

  find "$MANIFEST_ROOT" -type f | while IFS= read -r manifest; do
    digest=$(python3 -c '
import json, sys
try:
    data = json.load(open(sys.argv[1]))
    for layer in data.get("layers", []):
        if layer.get("mediaType") == "application/vnd.ollama.image.model":
            print(layer.get("digest", ""))
            break
except Exception:
    pass
' "$manifest")

    [[ -z "$digest" ]] && continue
    blob_path="$BLOBS_DIR/${digest/:/-}"
    [[ ! -f "$blob_path" ]] && continue

    model_name=$(basename "$(dirname "$manifest")")
    tag_name=$(basename "$manifest")
    safe_name=$(echo "${model_name}-${tag_name}" | tr -c 'a-zA-Z0-9._-' '_')
    dest_dir="$TARGET_ROOT/$safe_name"
    dest_file="$dest_dir/$safe_name.gguf"

    if [[ -e "$dest_file" ]]; then
      echo "[SKIP] Already linked: $safe_name"
      continue
    fi

    mkdir -p "$dest_dir"
    ln "$blob_path" "$dest_file"
    echo "[OK] Linked $safe_name -> $dest_file (0 extra disk space)"
  done

elif [[ "$DIRECTION" == "lmstudio-to-ollama" ]]; then
  if [[ ! -d "$LMSTUDIO_MODELS_DIR" ]]; then
    echo "Error: LM Studio models directory not found at $LMSTUDIO_MODELS_DIR" >&2
    exit 1
  fi

  find "$LMSTUDIO_MODELS_DIR" -type f -name "*.gguf" ! -name "*mmproj*" ! -path "*/ollama-linked/*" | while IFS= read -r gguf; do
    base=$(basename "$gguf" .gguf)
    ollama_name=$(echo "$base" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._-' '-')
    tmp_modelfile=$(mktemp)
    printf 'FROM "%s"\n' "$gguf" > "$tmp_modelfile"

    echo "[IMPORTING] $(basename "$gguf") -> ollama model '$ollama_name'..."
    ollama create "$ollama_name" -f "$tmp_modelfile"
    rm -f "$tmp_modelfile"
  done
fi
