#!/usr/bin/env bash
set -euo pipefail

# Share GGUF models between Ollama and LM Studio on macOS and Linux.
# - ollama-to-lmstudio: Creates hardlinks (0 extra disk space) in LM Studio's models folder,
#                       including vision projectors (mmproj) for multimodal models.
# - lmstudio-to-ollama: Imports LM Studio .gguf files into Ollama via `ollama create`.
# - both:               Runs both directions.
# Run with no arguments for an interactive menu.

# --- Auto-detect Ollama models directory ---
OLLAMA_MODELS_DIR="${OLLAMA_MODELS:-$HOME/.ollama/models}"

# --- Auto-detect LM Studio models directory ---
detect_lmstudio_dir() {
  local settings="$HOME/.lmstudio/settings.json"
  if [[ -f "$settings" ]] && command -v python3 >/dev/null 2>&1; then
    local custom
    custom=$(python3 -c '
import json, os, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
    folder = data.get("downloadsFolder", "")
    if folder:
        print(os.path.expanduser(folder))
except Exception:
    pass
' "$settings")
    if [[ -n "$custom" ]]; then
      printf '%s\n' "$custom"
      return
    fi
  fi

  if [[ -d "$HOME/.lmstudio/models" ]]; then
    printf '%s\n' "$HOME/.lmstudio/models"
  elif [[ -d "$HOME/.cache/lm-studio/models" ]]; then
    printf '%s\n' "$HOME/.cache/lm-studio/models"
  else
    printf '%s\n' "$HOME/.lmstudio/models"
  fi
}

LMSTUDIO_MODELS_DIR="$(detect_lmstudio_dir)"

# --- Resolve direction (CLI arg or interactive menu) ---
DIRECTION="${1:-}"
if [[ -z "$DIRECTION" ]]; then
  echo ""
  echo "Ollama <-> LM Studio Model Sync"
  echo "  Ollama dir:    $OLLAMA_MODELS_DIR"
  echo "  LM Studio dir: $LMSTUDIO_MODELS_DIR"
  echo ""
  echo "  1) Ollama -> LM Studio  (0 extra disk space, hardlinks)"
  echo "  2) LM Studio -> Ollama  (copies into Ollama via 'ollama create')"
  echo "  3) Both"
  echo ""
  read -r -p "Choose an option [1-3]: " choice
  case "$choice" in
    1) DIRECTION="ollama-to-lmstudio" ;;
    2) DIRECTION="lmstudio-to-ollama" ;;
    3) DIRECTION="both" ;;
    *)
      echo "Invalid choice. Exiting."
      exit 1
      ;;
  esac
fi

if [[ "$DIRECTION" != "ollama-to-lmstudio" && "$DIRECTION" != "lmstudio-to-ollama" && "$DIRECTION" != "both" ]]; then
  echo "Usage: $0 [ollama-to-lmstudio | lmstudio-to-ollama | both]"
  exit 1
fi

link_blob() {
  local src="$1"
  local dst="$2"
  local label="$3"

  if [[ -e "$dst" || -L "$dst" ]]; then
    echo "[SKIP] Already linked: $label"
    return 0
  fi

  mkdir -p "$(dirname "$dst")"
  if ln "$src" "$dst" 2>/dev/null; then
    echo "[OK]   Linked $label (0 extra disk space)"
  elif ln -s "$src" "$dst" 2>/dev/null; then
    echo "[OK]   Symlinked $label (different filesystem; keep Ollama model installed)"
  else
    echo "[WARN] Failed to link $label -> $dst" >&2
    return 1
  fi
}

sync_ollama_to_lmstudio() {
  if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is required to parse Ollama manifests." >&2
    exit 1
  fi

  local blobs_dir="$OLLAMA_MODELS_DIR/blobs"
  local manifests_v2="$OLLAMA_MODELS_DIR/manifests-v2"
  local manifests_v1="$OLLAMA_MODELS_DIR/manifests"
  local target_root="$LMSTUDIO_MODELS_DIR/ollama-linked"
  local manifest_root

  # Prefer manifests-v2 (modern Ollama) so deleted legacy entries in manifests/ are not re-linked
  if [[ -d "$manifests_v2" ]]; then
    manifest_root="$manifests_v2"
  elif [[ -d "$manifests_v1" ]]; then
    manifest_root="$manifests_v1"
  else
    echo "Error: No Ollama manifests folder found under '$OLLAMA_MODELS_DIR'." >&2
    exit 1
  fi

  printf '\n--- Ollama -> LM Studio ---\n'
  echo "Source: $manifest_root"
  echo "Target: $target_root"
  echo ""

  local linked=0
  while IFS= read -r -d '' manifest; do
    local model_name tag_name safe_name
    model_name=$(basename "$(dirname "$manifest")")
    tag_name=$(basename "$manifest")
    safe_name=$(printf '%s' "${model_name}-${tag_name}" | LC_ALL=C tr -c 'a-zA-Z0-9._-' '_' | sed -E 's/_+/_/g; s/^[_.]+//; s/[_.]+$//')

    # Print two lines: model_digest<TAB>projector_digest (empty if not GGUF)
    local result model_digest proj_digest
    result=$(python3 -c '
import json, os, sys

manifest_path, blobs_dir = sys.argv[1], sys.argv[2]
try:
    with open(manifest_path, encoding="utf-8") as f:
        doc = json.load(f)
except Exception:
    sys.exit(0)

# Handle newer Ollama manifest lists (pick gguf/llamacpp, skip mlx/safetensors)
if doc.get("mediaType") == "application/vnd.ollama.manifest.list.v2+json":
    gguf_entry = next(
        (m for m in doc.get("manifests", [])
         if m.get("format") == "gguf" or m.get("runner") == "llamacpp"),
        None,
    )
    if not gguf_entry or not gguf_entry.get("digest"):
        sys.exit(0)
    blob_path = os.path.join(blobs_dir, gguf_entry["digest"].replace(":", "-"))
    if not os.path.isfile(blob_path):
        sys.exit(0)
    try:
        with open(blob_path, encoding="utf-8") as f:
            doc = json.load(f)
    except Exception:
        sys.exit(0)

# Skip explicitly non-GGUF manifests
if doc.get("format") and doc.get("format") != "gguf":
    sys.exit(0)

model_digest = ""
proj_digest = ""
for layer in doc.get("layers", []):
    mt = layer.get("mediaType", "")
    if mt == "application/vnd.ollama.image.model" and not model_digest:
        model_digest = layer.get("digest", "")
    elif mt == "application/vnd.ollama.image.projector" and not proj_digest:
        proj_digest = layer.get("digest", "")

if model_digest:
    print(f"{model_digest}\t{proj_digest}")
' "$manifest" "$blobs_dir")

    if [[ -z "$result" ]]; then
      echo "[SKIP] Not a GGUF model: $safe_name"
      continue
    fi

    IFS=$'\t' read -r model_digest proj_digest <<< "$result"
    local blob_path="$blobs_dir/${model_digest/:/-}"
    if [[ ! -f "$blob_path" ]]; then
      echo "[WARN] Missing model blob for $safe_name: $blob_path" >&2
      continue
    fi

    local dest_dir="$target_root/$safe_name"
    local dest_file="$dest_dir/$safe_name.gguf"
    local existed=0
    [[ -e "$dest_file" || -L "$dest_file" ]] && existed=1

    link_blob "$blob_path" "$dest_file" "$safe_name" || true
    if [[ "$existed" -eq 0 && ( -e "$dest_file" || -L "$dest_file" ) ]]; then
      linked=$((linked + 1))
    fi

    # Link vision projector (mmproj) if present so multimodal models keep image support
    if [[ -n "${proj_digest:-}" ]]; then
      local proj_blob="$blobs_dir/${proj_digest/:/-}"
      if [[ -f "$proj_blob" ]]; then
        link_blob "$proj_blob" "$dest_dir/mmproj-$safe_name.gguf" "mmproj-$safe_name (vision)" || true
      fi
    fi
  done < <(find "$manifest_root" -type f -print0)

  printf "\nDone. Newly linked models: %d. Refresh LM Studio's 'My Models' tab if it is open.\n" "$linked"
}

sync_lmstudio_to_ollama() {
  if ! command -v ollama >/dev/null 2>&1; then
    echo "Error: 'ollama' CLI not found in PATH." >&2
    exit 1
  fi

  if [[ ! -d "$LMSTUDIO_MODELS_DIR" ]]; then
    echo "Error: LM Studio models directory not found at '$LMSTUDIO_MODELS_DIR'." >&2
    exit 1
  fi

  printf '\n--- LM Studio -> Ollama ---\n'
  echo "Source: $LMSTUDIO_MODELS_DIR"
  echo "Note: 'ollama create' copies weights into Ollama's store (uses extra disk space)."
  echo ""

  local existing_models
  existing_models=$(ollama list 2>/dev/null | awk 'NR>1 {print $1; if ($1 ~ /:latest$/) {sub(/:latest$/, "", $1); print $1}}' || true)

  local tmp_modelfile=""
  trap '[[ -n "${tmp_modelfile:-}" ]] && rm -f "$tmp_modelfile"' RETURN

  local found=0
  while IFS= read -r -d '' gguf; do
    found=1
    local fname base ollama_name
    fname=$(basename "$gguf")
    base="${fname%.gguf}"

    # Skip sharded GGUFs (Ollama cannot import individual shards)
    if [[ "$base" =~ -[0-9]{5}-of-[0-9]{5}$ ]]; then
      echo "[SKIP] Sharded GGUF detected: $fname. Merge shards first with 'llama-gguf-split --merge' before importing to Ollama."
      continue
    fi

    ollama_name=$(printf '%s' "$base" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9._-' '-' | sed -E 's/-+/-/g; s/^[-.]+//; s/[-.]+$//')

    if grep -Fxq "$ollama_name" <<< "$existing_models" || grep -Fxq "${ollama_name}:latest" <<< "$existing_models"; then
      echo "[SKIP] Already in Ollama: $ollama_name"
      continue
    fi

    tmp_modelfile=$(mktemp)
    printf 'FROM "%s"\n' "$gguf" > "$tmp_modelfile"

    echo "[IMPORTING] $fname -> $ollama_name ..."
    if ollama create "$ollama_name" -f "$tmp_modelfile"; then
      echo "[OK]   Imported $ollama_name"
      existing_models+=$'\n'"$ollama_name"
    else
      echo "[WARN] 'ollama create $ollama_name' failed." >&2
    fi
    rm -f "$tmp_modelfile"
    tmp_modelfile=""
  done < <(find "$LMSTUDIO_MODELS_DIR" -type f -name "*.gguf" ! -iname "*mmproj*" ! -path "*/ollama-linked/*" -print0)

  if [[ "$found" -eq 0 ]]; then
    echo "No standalone LM Studio .gguf models found to import."
  fi
  printf '\nDone.\n'
}

if [[ "$DIRECTION" == "ollama-to-lmstudio" || "$DIRECTION" == "both" ]]; then
  sync_ollama_to_lmstudio
fi
if [[ "$DIRECTION" == "lmstudio-to-ollama" || "$DIRECTION" == "both" ]]; then
  sync_lmstudio_to_ollama
fi
