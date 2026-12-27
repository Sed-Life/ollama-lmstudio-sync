<#
.SYNOPSIS
    Share GGUF models between Ollama and LM Studio on Windows.
    - OllamaToLMStudio: Creates hardlinks (0 extra disk space) in LM Studio's models folder,
                        including vision projectors (mmproj) for multimodal models.
    - LMStudioToOllama: Imports LM Studio .gguf files into Ollama via `ollama create`.
    - Both: Runs both directions.
    Run with no arguments for an interactive menu.
#>
param(
    [ValidateSet("OllamaToLMStudio", "LMStudioToOllama", "Both")]
    [string]$Direction
)

$ErrorActionPreference = "Stop"

# --- Auto-detect Ollama models directory ---
$OllamaModelsDir = if ($env:OLLAMA_MODELS) {
    $env:OLLAMA_MODELS
} else {
    Join-Path $env:USERPROFILE ".ollama\models"
}

# --- Auto-detect LM Studio models directory ---
$LMStudioModelsDir = Join-Path $env:USERPROFILE ".lmstudio\models"
$LMStudioSettings = Join-Path $env:USERPROFILE ".lmstudio\settings.json"
if (Test-Path $LMStudioSettings) {
    try {
        $settings = Get-Content $LMStudioSettings -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($settings.downloadsFolder) {
            $LMStudioModelsDir = $settings.downloadsFolder
        }
    } catch {
        # Ignore malformed settings.json and fall back to default path
    }
}

# --- Interactive menu if no -Direction argument is provided ---
if (-not $Direction) {
    Write-Host ""
    Write-Host "Ollama <-> LM Studio Model Sync" -ForegroundColor Cyan
    Write-Host "  Ollama dir:    $OllamaModelsDir"
    Write-Host "  LM Studio dir: $LMStudioModelsDir"
    Write-Host ""
    Write-Host "  1) Ollama -> LM Studio  (0 extra disk space, hardlinks)"
    Write-Host "  2) LM Studio -> Ollama  (copies into Ollama via 'ollama create')"
    Write-Host "  3) Both"
    Write-Host ""
    $choice = Read-Host "Choose an option [1-3]"
    switch ($choice.Trim()) {
        "1" { $Direction = "OllamaToLMStudio" }
        "2" { $Direction = "LMStudioToOllama" }
        "3" { $Direction = "Both" }
        default {
            Write-Host "Invalid choice. Exiting." -ForegroundColor Yellow
            exit 1
        }
    }
}

function Get-SafeName {
    param([string]$Raw)
    $clean = $Raw -replace "[^a-zA-Z0-9._-]", "_"
    $clean = $clean -replace "_+", "_"
    return $clean.Trim("_", ".")
}

function Get-OllamaModelName {
    param([string]$BaseName)
    $clean = $BaseName.ToLowerInvariant() -replace "[^a-z0-9._-]", "-"
    $clean = $clean -replace "-+", "-"
    return $clean.Trim("-", ".")
}

function Resolve-GgufManifest {
    param(
        [string]$ManifestPath,
        [string]$BlobsDir
    )
    $doc = Get-Content $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json

    # Newer Ollama stores a manifest list pointing to format-specific manifest blobs (gguf vs mlx)
    if ($doc.mediaType -eq "application/vnd.ollama.manifest.list.v2+json" -and $doc.manifests) {
        $ggufEntry = $doc.manifests | Where-Object {
            $_.format -eq "gguf" -or $_.runner -eq "llamacpp"
        } | Select-Object -First 1

        if (-not $ggufEntry -or -not $ggufEntry.digest) {
            return $null
        }

        $blobPath = Join-Path $BlobsDir ($ggufEntry.digest -replace ":", "-")
        if (-not (Test-Path $blobPath)) {
            return $null
        }
        $doc = Get-Content $blobPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }

    # Skip non-GGUF manifests (e.g., safetensors / MLX-only)
    if ($doc.format -and $doc.format -ne "gguf") {
        return $null
    }

    return $doc
}

function New-ModelHardLink {
    param(
        [string]$SourceBlob,
        [string]$DestFile,
        [string]$Label
    )
    if (Test-Path $DestFile) {
        Write-Host "[SKIP] Already linked: $Label" -ForegroundColor DarkGray
        return
    }

    $destDir = Split-Path -Parent $DestFile
    if (-not (Test-Path $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }

    try {
        New-Item -ItemType HardLink -Path $DestFile -Target $SourceBlob | Out-Null
        Write-Host "[OK]   Linked $Label (0 extra disk space)" -ForegroundColor Green
    } catch {
        Write-Warning "Could not hardlink $Label -> $DestFile. Note: hardlinks require both folders to be on the same drive. Error: $_"
    }
}

function Sync-OllamaToLMStudio {
    $BlobsDir = Join-Path $OllamaModelsDir "blobs"
    $ManifestsV2 = Join-Path $OllamaModelsDir "manifests-v2"
    $ManifestsV1 = Join-Path $OllamaModelsDir "manifests"
    $TargetRoot = Join-Path $LMStudioModelsDir "ollama-linked"

    # Prefer manifests-v2 (modern Ollama) so deleted legacy entries in manifests/ are not re-linked
    if (Test-Path $ManifestsV2) {
        $ManifestRoot = $ManifestsV2
    } elseif (Test-Path $ManifestsV1) {
        $ManifestRoot = $ManifestsV1
    } else {
        Write-Error "No Ollama manifests folder found under '$OllamaModelsDir'."
        exit 1
    }

    Write-Host "`n--- Ollama -> LM Studio ---" -ForegroundColor Cyan
    Write-Host "Source: $ManifestRoot"
    Write-Host "Target: $TargetRoot`n"

    $Manifests = Get-ChildItem -Path $ManifestRoot -Recurse -File
    if (-not $Manifests) {
        Write-Host "No Ollama models found." -ForegroundColor Yellow
        return
    }

    $linked = 0
    foreach ($m in $Manifests) {
        try {
            $modelName = $m.Directory.Name
            $tagName = $m.Name
            $safeName = Get-SafeName "$modelName-$tagName"

            $doc = Resolve-GgufManifest -ManifestPath $m.FullName -BlobsDir $BlobsDir
            if (-not $doc -or -not $doc.layers) {
                Write-Host "[SKIP] Not a GGUF model: $safeName" -ForegroundColor DarkGray
                continue
            }

            $modelLayer = $doc.layers | Where-Object { $_.mediaType -eq "application/vnd.ollama.image.model" } | Select-Object -First 1
            if (-not $modelLayer) { continue }

            $blobPath = Join-Path $BlobsDir ($modelLayer.digest -replace ":", "-")
            if (-not (Test-Path $blobPath)) {
                Write-Warning "Missing model blob for ${safeName}: $blobPath"
                continue
            }

            $destDir = Join-Path $TargetRoot $safeName
            $destFile = Join-Path $destDir "$safeName.gguf"
            $existedBefore = Test-Path $destFile
            New-ModelHardLink -SourceBlob $blobPath -DestFile $destFile -Label $safeName
            if (-not $existedBefore -and (Test-Path $destFile)) { $linked++ }

            # Link vision projector (mmproj) if present so multimodal models keep image support
            $projLayer = $doc.layers | Where-Object { $_.mediaType -eq "application/vnd.ollama.image.projector" } | Select-Object -First 1
            if ($projLayer) {
                $projBlob = Join-Path $BlobsDir ($projLayer.digest -replace ":", "-")
                if (Test-Path $projBlob) {
                    $projDest = Join-Path $destDir "mmproj-$safeName.gguf"
                    New-ModelHardLink -SourceBlob $projBlob -DestFile $projDest -Label "mmproj-$safeName (vision)"
                }
            }
        } catch {
            Write-Warning "Failed to process $($m.FullName): $_"
        }
    }

    Write-Host "`nDone. Newly linked models: $linked. Refresh LM Studio's 'My Models' tab if it is open." -ForegroundColor Cyan
}

function Sync-LMStudioToOllama {
    if (-not (Get-Command ollama -ErrorAction SilentlyContinue)) {
        Write-Error "Ollama CLI ('ollama') not found in PATH. Install Ollama or restart your terminal."
        exit 1
    }

    if (-not (Test-Path $LMStudioModelsDir)) {
        Write-Error "LM Studio models directory not found at '$LMStudioModelsDir'."
        exit 1
    }

    Write-Host "`n--- LM Studio -> Ollama ---" -ForegroundColor Cyan
    Write-Host "Source: $LMStudioModelsDir"
    Write-Host "Note: 'ollama create' copies weights into Ollama's store (uses extra disk space).`n" -ForegroundColor DarkGray

    # Collect existing Ollama model names to skip duplicates
    $existing = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $ollamaList = ollama list 2>$null
    if ($LASTEXITCODE -eq 0 -and $ollamaList) {
        foreach ($line in ($ollamaList | Select-Object -Skip 1)) {
            if ($line -match '^(\S+)') {
                $full = $Matches[1]
                [void]$existing.Add($full)
                if ($full.EndsWith(":latest")) {
                    [void]$existing.Add($full.Substring(0, $full.Length - 7))
                }
            }
        }
    }

    $ggufs = Get-ChildItem -Path $LMStudioModelsDir -Recurse -Filter "*.gguf" | Where-Object {
        $_.Name -notlike "*mmproj*" -and $_.FullName -notlike "*\ollama-linked\*"
    }

    if (-not $ggufs) {
        Write-Host "No standalone LM Studio .gguf models found to import." -ForegroundColor Yellow
        return
    }

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    foreach ($g in $ggufs) {
        # Warn and skip sharded GGUFs (Ollama cannot import individual shards)
        if ($g.BaseName -match '-\d{5}-of-\d{5}$') {
            Write-Warning "[SKIP] Sharded GGUF detected: $($g.Name). Merge shards first with 'llama-gguf-split --merge' before importing to Ollama."
            continue
        }

        $ollamaName = Get-OllamaModelName $g.BaseName
        if ($existing.Contains($ollamaName) -or $existing.Contains("${ollamaName}:latest")) {
            Write-Host "[SKIP] Already in Ollama: $ollamaName" -ForegroundColor DarkGray
            continue
        }

        $modelfile = Join-Path $env:TEMP "Modelfile.$ollamaName"
        try {
            [System.IO.File]::WriteAllText($modelfile, "FROM `"$($g.FullName)`"`n", $utf8NoBom)
            Write-Host "[IMPORTING] $($g.Name) -> $ollamaName ..." -ForegroundColor Cyan
            ollama create $ollamaName -f $modelfile
            if ($LASTEXITCODE -eq 0) {
                Write-Host "[OK]   Imported $ollamaName" -ForegroundColor Green
                [void]$existing.Add($ollamaName)
            } else {
                Write-Warning "[FAIL] 'ollama create $ollamaName' exited with code $LASTEXITCODE"
            }
        } finally {
            Remove-Item $modelfile -ErrorAction SilentlyContinue
        }
    }

    Write-Host "`nDone." -ForegroundColor Cyan
}

if ($Direction -eq "OllamaToLMStudio" -or $Direction -eq "Both") {
    Sync-OllamaToLMStudio
}
if ($Direction -eq "LMStudioToOllama" -or $Direction -eq "Both") {
    Sync-LMStudioToOllama
}
