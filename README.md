# Ollama ↔ LM Studio Model Sync

Share local GGUF models between **Ollama** and **LM Studio** on **Windows, macOS, and Linux**:

* **Ollama → LM Studio:** Creates **hardlinks** (uses **0 extra disk space**) from Ollama's `blobs` into LM Studio's `models/ollama-linked/` folder.
* **LM Studio → Ollama:** Imports `.gguf` files from LM Studio's `models` folder into Ollama using `ollama create`.

---

## Installation

```bash
git clone https://github.com/Sed-Life/ollama-lmstudio-sync.git
cd ollama-lmstudio-sync
```

---

## Usage

### Windows (PowerShell)

**Ollama → LM Studio** (0 extra disk space):
```powershell
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction OllamaToLMStudio
```

**LM Studio → Ollama**:
```powershell
powershell -ExecutionPolicy Bypass -File .\sync-models.ps1 -Direction LMStudioToOllama
```

---

### macOS & Linux (Bash)

Make the script executable once:
```bash
chmod +x sync-models.sh
```

**Ollama → LM Studio** (0 extra disk space):
```bash
./sync-models.sh ollama-to-lmstudio
```

**LM Studio → Ollama**:
```bash
./sync-models.sh lmstudio-to-ollama
```

---

## Notes
* **Hardlinks require same-drive/filesystem:** On Windows, macOS, and Linux, hardlinks only work when `~/.ollama/models` and `~/.lmstudio/models` are on the same drive/filesystem.
* **Restart/Refresh LM Studio:** After running `OllamaToLMStudio`, refresh or reopen LM Studio's **My Models** tab to see the newly linked models.
