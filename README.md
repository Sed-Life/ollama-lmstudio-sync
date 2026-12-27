# Ollama ↔ LM Studio Model Sync

Share local **GGUF** models between **Ollama** and **LM Studio** on **Windows, macOS, and Linux** — no duplicate downloads needed.

| Direction | How it works | Extra disk space |
| :--- | :--- | :--- |
| **Ollama → LM Studio** | Creates hardlinks from Ollama's blob store into LM Studio's `ollama-linked/` folder (including vision `mmproj` projectors) | **0 bytes** (hardlink) |
| **LM Studio → Ollama** | Imports standalone `.gguf` files into Ollama via `ollama create` | Copies weights (Ollama requirement) |

> Supports **modern Ollama (`manifests-v2` + manifest lists)**, **legacy Ollama (`manifests`)**, custom `OLLAMA_MODELS` directories, custom LM Studio `downloadsFolder` (`settings.json`), and skips MLX/non-GGUF and duplicate models automatically.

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
- `1` — Ollama → LM Studio
- `2` — LM Studio → Ollama
- `3` — Both

---

## Direct Commands (No Menu)

### Windows (PowerShell)
```powershell
# Ollama -> LM Studio (0 extra disk space)
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction OllamaToLMStudio

# LM Studio -> Ollama
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction LMStudioToOllama

# Both
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction Both
```

### macOS & Linux (Bash)
```bash
# Ollama -> LM Studio (0 extra disk space)
./sync-models.sh ollama-to-lmstudio

# LM Studio -> Ollama
./sync-models.sh lmstudio-to-ollama

# Both
./sync-models.sh both
```

---

## Requirements & Notes

* **Requirements:**
  * **Windows:** PowerShell (built in) + Ollama CLI (only for LM Studio → Ollama).
  * **macOS / Linux:** Bash + `python3` (for Ollama → LM Studio) + Ollama CLI (for LM Studio → Ollama).
* **Refresh LM Studio:** After linking models from Ollama, refresh or restart LM Studio (or run `lms ls`) to see them under **My Models**.
* **Different drives/filesystems:**
  * On **macOS/Linux**, if Ollama and LM Studio are on different drives, the script automatically falls back to symlinks (keep the original Ollama model installed so the symlink stays valid).
  * On **Windows**, hardlinks require both model folders to be on the **same drive** (e.g., both on `C:` or both on `D:`).
* **Sharded GGUFs:** Multi-part files like `*-00001-of-00002.gguf` are skipped when importing to Ollama because `ollama create` requires a single merged `.gguf` (merge first with `llama-gguf-split --merge`).
* **Tip (Built-in LM Studio CLI):** For a single standalone `.gguf` file, LM Studio also has a built-in command:
  ```bash
  lms import --hard-link /path/to/model.gguf
  ```
  *(It cannot import Ollama's hashed `sha256-...` blob files directly, which is why this script handles the manifest lookup and `.gguf` linking for you.)*
