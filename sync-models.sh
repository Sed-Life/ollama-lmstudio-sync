#!/usr/bin/env bash
set -euo pipefail

# Share GGUF models between Ollama and LM Studio on macOS and Linux with zero duplicate disk space.
# - ollama-to-lmstudio: Creates hardlinks (0 extra bytes) in LM Studio's models/ollama-linked folder,
#                       updates stale links, and prunes orphaned links for models removed from Ollama.
# - lmstudio-to-ollama: Pre-hardlinks standalone .gguf files into Ollama's blob store (0 extra bytes,
#                       no copy) before running `ollama create`. Deduplicates identical blobs.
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
  echo "Ollama <-> LM Studio Model Sync (Zero-Copy / Hardlinks)"
  echo "  Ollama dir:    $OLLAMA_MODELS_DIR"
  echo "  LM Studio dir: $LMSTUDIO_MODELS_DIR"
  echo ""
  echo "  1) Ollama -> LM Studio  (0 extra disk space + prune deleted models)"
  echo "  2) LM Studio -> Ollama  (0 extra disk space, pre-hardlinked blob)"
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

sha256_file() {
  local f="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$f" | awk '{print $1}'
  else
    python3 -c '
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as fp:
    for chunk in iter(lambda: fp.read(8 * 1024 * 1024), b""):
        h.update(chunk)
print(h.hexdigest())
' "$f"
  fi
}

same_device() {
  local a="$1" b="$2"
  local dev_a dev_b
  if stat -c '%d' "$a" >/dev/null 2>&1; then
    dev_a=$(stat -c '%d' "$a")
    dev_b=$(stat -c '%d' "$b")
  else
    dev_a=$(stat -f '%d' "$a")
    dev_b=$(stat -f '%d' "$b")
  fi
  [[ "$dev_a" == "$dev_b" ]]
}

# Returns: 0 = skipped, 1 = failed, 2 = relinked, 3 = linked
link_blob() {
  local src="$1"
  local dst="$2"
  local label="$3"

  if [[ -e "$dst" || -L "$dst" ]]; then
    if [[ "$src" -ef "$dst" ]]; then
      echo "[SKIP] Already linked: $label"
      return 0
    fi
    # Stale standalone file or linked to an older blob -> atomically replace with hardlink
    local tmp_link="${dst}.tmp-link"
    rm -f "$tmp_link"
    if ln "$src" "$tmp_link" 2>/dev/null; then
      mv -f "$tmp_link" "$dst"
      echo "[FIX]  Re-linked $label to current Ollama blob (reclaimed duplicate space)"
      return 2
    fi
    rm -f "$tmp_link"
    echo "[WARN] Could not re-link $label -> $dst" >&2
    return 1
  fi

  mkdir -p "$(dirname "$dst")"
  if ln "$src" "$dst" 2>/dev/null; then
    echo "[OK]   Linked $label (0 extra disk space)"
    return 3
  elif ln -s "$src" "$dst" 2>/dev/null; then
    echo "[OK]   Symlinked $label (different filesystem; keep Ollama model installed)"
    return 3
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

  local active_list
  active_list=$(mktemp)
  trap 'rm -f "$active_list"' RETURN

  local linked=0 relinked=0 pruned=0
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

    printf '%s\n' "$safe_name" >> "$active_list"

    local dest_dir="$target_root/$safe_name"
    local dest_file="$dest_dir/$safe_name.gguf"
    local rc=0
    link_blob "$blob_path" "$dest_file" "$safe_name" || rc=$?
    if [[ "$rc" -eq 3 ]]; then
      linked=$((linked + 1))
    elif [[ "$rc" -eq 2 ]]; then
      relinked=$((relinked + 1))
    fi

    # Link vision projector (mmproj) if present so multimodal models keep image support
    local proj_dest="$dest_dir/mmproj-$safe_name.gguf"
    if [[ -n "${proj_digest:-}" ]]; then
      local proj_blob="$blobs_dir/${proj_digest/:/-}"
      if [[ -f "$proj_blob" ]]; then
        link_blob "$proj_blob" "$proj_dest" "mmproj-$safe_name (vision)" || true
      fi
    elif [[ -e "$proj_dest" || -L "$proj_dest" ]]; then
      rm -f "$proj_dest"
      echo "[PRUNE] Removed stale vision projector: mmproj-$safe_name.gguf"
    fi
  done < <(find "$manifest_root" -type f -print0)

  # Prune orphaned folders in ollama-linked/ whose Ollama model was deleted.
  # Without this, the remaining hardlink keeps the deleted model's blob alive on disk!
  if [[ -d "$target_root" ]]; then
    while IFS= read -r -d '' dir; do
      local dname
      dname=$(basename "$dir")
      if ! grep -Fxq "$dname" "$active_list"; then
        rm -rf "$dir"
        echo "[PRUNE] Removed orphaned link folder: $dname"
        pruned=$((pruned + 1))
      fi
    done < <(find "$target_root" -mindepth 1 -maxdepth 1 -type d -print0)
  fi

  printf "\nDone. Newly linked: %d | Re-linked: %d | Pruned orphaned: %d. Refresh LM Studio's 'My Models' tab if open.\n" "$linked" "$relinked" "$pruned"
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

  local blobs_dir="$OLLAMA_MODELS_DIR/blobs"
  mkdir -p "$blobs_dir"

  if ! same_device "$LMSTUDIO_MODELS_DIR" "$blobs_dir"; then
    echo "[WARN] Ollama dir ($OLLAMA_MODELS_DIR) and LM Studio dir ($LMSTUDIO_MODELS_DIR) are on different filesystems." >&2
    echo "[WARN] Zero-copy hardlinking requires the same filesystem. Skipping LM Studio -> Ollama to avoid copying model files." >&2
    return 0
  fi

  printf '\n--- LM Studio -> Ollama (Zero-Copy) ---\n'
  echo "Source: $LMSTUDIO_MODELS_DIR"
  echo "Blobs:  $blobs_dir"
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

    echo "[HASH]      Computing SHA-256 for $fname..."
    local sha256 blob_path
    sha256=$(sha256_file "$gguf")
    blob_path="$blobs_dir/sha256-$sha256"

    # Pre-hardlink the LM Studio file into Ollama's blob store so `ollama create`
    # reuses the existing blob instead of copying gigabytes of weights.
    if [[ ! -e "$blob_path" ]]; then
      ln "$gguf" "$blob_path"
      echo "[LINK]      Hardlinked blob sha256-${sha256:0:12}... (0 extra disk space)"
    elif ! [[ "$gguf" -ef "$blob_path" ]]; then
      link_blob "$blob_path" "$gguf" "$fname" || true
    fi

    tmp_modelfile=$(mktemp)
    printf 'FROM "%s"\n' "$gguf" > "$tmp_modelfile"

    echo "[IMPORTING] $fname -> $ollama_name (reusing hardlinked blob)..."
    if ollama create "$ollama_name" -f "$tmp_modelfile"; then
      echo "[OK]        Imported $ollama_name (0 extra disk space)"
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
