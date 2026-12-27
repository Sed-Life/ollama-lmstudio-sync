# Ollama ↔ LM Studio Model Sync

Share local **GGUF** models between **Ollama** and **LM Studio** on **Windows, macOS, and Linux** — **single copy on disk, 0 extra disk space, NO copies.**

| Direction | How it works | Extra disk space |
| :--- | :--- | :--- |
| **Ollama → LM Studio** | Hardlinks Ollama's blob store into LM Studio's `ollama-linked/` folder (including vision `mmproj` projectors), re-links stale files, and **prunes orphaned links** for deleted Ollama models | **0 bytes** (hardlink) |
| **LM Studio → Ollama** | Pre-hardlinks standalone `.gguf` files into Ollama's `blobs/sha256-<hash>` store before running `ollama create`, so Ollama reuses the exact same inode instead of copying weights | **0 bytes** (hardlink) |

> **Why pruning matters:** On NTFS and POSIX filesystems, a hardlink keeps a file's data allocated until *all* links to it are deleted. If you run `ollama rm <model>`, the surviving hardlink inside `ollama-linked/` will still occupy the full model size on disk until you re-run this script to prune it.

> Supports **modern Ollama (`manifests-v2` + manifest lists)**, **legacy Ollama (`manifests`)**, custom `OLLAMA_MODELS` directories, custom LM Studio `downloadsFolder` (`settings.json`), and skips MLX/non-GGUF, sharded, and cross-drive models automatically.

---

## Quick Start

### 1. Download
```bash
git clone https://github.com/Sed-Life/ollama-lmstudio-sync.git
cd ollama-lmstudio-sync
```

### 2. Run (Interactive Menu — Easiest)

**Windows (PowerShell):**
```powershell
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1
```

**macOS & Linux:**
```bash
./sync-models.sh
```
*(If you get a permission error, run `chmod +x sync-models.sh` once.)*

Then pick:
- `1` — Ollama → LM Studio (link + prune deleted Ollama models)
- `2` — LM Studio → Ollama (zero-copy pre-hardlink import)
- `3` — Both

---

## Direct Commands (No Menu)

### Windows (PowerShell)
```powershell
# Ollama -> LM Studio (0 extra disk space + prune deleted models)
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction OllamaToLMStudio

# LM Studio -> Ollama (0 extra disk space, pre-hardlinked blob)
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction LMStudioToOllama

# Both
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction Both
```

### macOS & Linux (Bash)
```bash
# Ollama -> LM Studio (0 extra disk space + prune deleted models)
./sync-models.sh ollama-to-lmstudio

# LM Studio -> Ollama (0 extra disk space, pre-hardlinked blob)
./sync-models.sh lmstudio-to-ollama

# Both
./sync-models.sh both
```

---

## Requirements & Notes

* **Same drive / filesystem required for hardlinks:** Both `OLLAMA_MODELS` and LM Studio's `models` folder must live on the same drive/filesystem (e.g., both on `C:` or both on `D:`). To prevent silent multi-GB duplication, the scripts **skip** hardlinking/importing across different drives instead of copying.
* **After deleting a model from Ollama (`ollama rm`):** Re-run the script (`OllamaToLMStudio` / `ollama-to-lmstudio`) so it prunes the orphaned hardlink in `ollama-linked/` and actually frees the disk space.
* **Requirements:**
  * **Windows:** PowerShell (built in) + Ollama CLI (only for LM Studio → Ollama).
  * **macOS / Linux:** Bash + `python3` (for Ollama → LM Studio) + Ollama CLI (for LM Studio → Ollama).
* **Refresh LM Studio:** After syncing, refresh or restart LM Studio (or run `lms ls`) to see updates under **My Models**.
* **Sharded GGUFs:** Multi-part files like `*-00001-of-00002.gguf` are skipped when importing to Ollama because `ollama create` requires a single merged `.gguf` (merge first with `llama-gguf-split --merge`).
