<#
.SYNOPSIS
    Share GGUF models between Ollama and LM Studio on Windows with zero duplicate disk space.
    - OllamaToLMStudio: Creates hardlinks (0 extra bytes) in LM Studio's models/ollama-linked folder,
                        updates stale links, and prunes orphaned links for models removed from Ollama.
    - LMStudioToOllama: Pre-hardlinks standalone .gguf files into Ollama's blob store (0 extra bytes,
                        no copy) before running `ollama create`. Deduplicates identical blobs.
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
    Write-Host "Ollama <-> LM Studio Model Sync (Zero-Copy / Hardlinks)" -ForegroundColor Cyan
    Write-Host "  Ollama dir:    $OllamaModelsDir"
    Write-Host "  LM Studio dir: $LMStudioModelsDir"
    Write-Host ""
    Write-Host "  1) Ollama -> LM Studio  (0 extra disk space + prune deleted models)"
    Write-Host "  2) LM Studio -> Ollama  (0 extra disk space, pre-hardlinked blob)"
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

function Test-SameDrive {
    param([string]$PathA, [string]$PathB)
    $rootA = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($PathA))
    $rootB = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($PathB))
    return ($rootA -ieq $rootB)
}

function Test-SameFile {
    param([string]$PathA, [string]$PathB)
    if (-not (Test-Path -LiteralPath $PathA) -or -not (Test-Path -LiteralPath $PathB)) {
        return $false
    }
    $fullA = [System.IO.Path]::GetFullPath($PathA)
    $fullB = [System.IO.Path]::GetFullPath($PathB)
    if ($fullA -ieq $fullB) { return $true }
    if (-not (Test-SameDrive -PathA $fullA -PathB $fullB)) { return $false }

    $driveRoot = [System.IO.Path]::GetPathRoot($fullA)
    $links = fsutil hardlink list "$fullA" 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $links) {
        return $false
    }
    foreach ($rel in $links) {
        $candidate = Join-Path $driveRoot ($rel.TrimStart('\'))
        if ([System.IO.Path]::GetFullPath($candidate) -ieq $fullB) {
            return $true
        }
    }
    return $false
}

function Get-StreamSha256 {
    param([string]$FilePath)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $hashBytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Resolve-GgufManifest {
    param(
        [string]$ManifestPath,
        [string]$BlobsDir
    )
    $doc = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json

    # Newer Ollama stores a manifest list pointing to format-specific manifest blobs (gguf vs mlx)
    if ($doc.mediaType -eq "application/vnd.ollama.manifest.list.v2+json" -and $doc.manifests) {
        $ggufEntry = $doc.manifests | Where-Object {
            $_.format -eq "gguf" -or $_.runner -eq "llamacpp"
        } | Select-Object -First 1

        if (-not $ggufEntry -or -not $ggufEntry.digest) {
            return $null
        }

        $blobPath = Join-Path $BlobsDir ($ggufEntry.digest -replace ":", "-")
        if (-not (Test-Path -LiteralPath $blobPath)) {
            return $null
        }
        $doc = Get-Content -LiteralPath $blobPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }

    # Skip non-GGUF manifests (e.g., safetensors / MLX-only)
    if ($doc.format -and $doc.format -ne "gguf") {
        return $null
    }

    return $doc
}

function Set-ModelHardLink {
    param(
        [string]$SourceBlob,
        [string]$DestFile,
        [string]$Label
    )
    if (Test-Path -LiteralPath $DestFile) {
        if (Test-SameFile -PathA $SourceBlob -PathB $DestFile) {
            Write-Host "[SKIP] Already linked: $Label" -ForegroundColor DarkGray
            return "skipped"
        }
        # Stale standalone file or linked to an older blob -> replace with hardlink to current blob
        $tmpLink = "$DestFile.tmp-link"
        try {
            if (Test-Path -LiteralPath $tmpLink) { Remove-Item -LiteralPath $tmpLink -Force }
            New-Item -ItemType HardLink -Path $tmpLink -Target $SourceBlob | Out-Null
            Move-Item -LiteralPath $tmpLink -Destination $DestFile -Force
            Write-Host "[FIX]  Re-linked $Label to current Ollama blob (reclaimed duplicate space)" -ForegroundColor Yellow
            return "relinked"
        } catch {
            if (Test-Path -LiteralPath $tmpLink) { Remove-Item -LiteralPath $tmpLink -Force -ErrorAction SilentlyContinue }
            Write-Warning "Could not re-link $Label -> $DestFile. Error: $_"
            return "failed"
        }
    }

    $destDir = Split-Path -Parent $DestFile
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }

    try {
        New-Item -ItemType HardLink -Path $DestFile -Target $SourceBlob | Out-Null
        Write-Host "[OK]   Linked $Label (0 extra disk space)" -ForegroundColor Green
        return "linked"
    } catch {
        Write-Warning "Could not hardlink $Label -> $DestFile. Note: hardlinks require both folders to be on the same drive. Error: $_"
        return "failed"
    }
}

function Sync-OllamaToLMStudio {
    $BlobsDir = Join-Path $OllamaModelsDir "blobs"
    $ManifestsV2 = Join-Path $OllamaModelsDir "manifests-v2"
    $ManifestsV1 = Join-Path $OllamaModelsDir "manifests"
    $TargetRoot = Join-Path $LMStudioModelsDir "ollama-linked"

    # Prefer manifests-v2 (modern Ollama) so deleted legacy entries in manifests/ are not re-linked
    if (Test-Path -LiteralPath $ManifestsV2) {
        $ManifestRoot = $ManifestsV2
    } elseif (Test-Path -LiteralPath $ManifestsV1) {
        $ManifestRoot = $ManifestsV1
    } else {
        Write-Error "No Ollama manifests folder found under '$OllamaModelsDir'."
        exit 1
    }

    if (-not (Test-SameDrive -PathA $OllamaModelsDir -PathB $LMStudioModelsDir)) {
        Write-Warning "Ollama dir ($OllamaModelsDir) and LM Studio dir ($LMStudioModelsDir) are on different drives."
        Write-Warning "Hardlinks require the same drive. Skipping to avoid copying model files."
        return
    }

    Write-Host "`n--- Ollama -> LM Studio ---" -ForegroundColor Cyan
    Write-Host "Source: $ManifestRoot"
    Write-Host "Target: $TargetRoot`n"

    $Manifests = Get-ChildItem -LiteralPath $ManifestRoot -Recurse -File
    $activeModels = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $linked = 0
    $relinked = 0
    $pruned = 0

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
            if (-not (Test-Path -LiteralPath $blobPath)) {
                Write-Warning "Missing model blob for ${safeName}: $blobPath"
                continue
            }

            [void]$activeModels.Add($safeName)

            $destDir = Join-Path $TargetRoot $safeName
            $destFile = Join-Path $destDir "$safeName.gguf"
            $status = Set-ModelHardLink -SourceBlob $blobPath -DestFile $destFile -Label $safeName
            if ($status -eq "linked") { $linked++ }
            elseif ($status -eq "relinked") { $relinked++ }

            # Link vision projector (mmproj) if present so multimodal models keep image support
            $projLayer = $doc.layers | Where-Object { $_.mediaType -eq "application/vnd.ollama.image.projector" } | Select-Object -First 1
            $projDest = Join-Path $destDir "mmproj-$safeName.gguf"
            if ($projLayer) {
                $projBlob = Join-Path $BlobsDir ($projLayer.digest -replace ":", "-")
                if (Test-Path -LiteralPath $projBlob) {
                    $null = Set-ModelHardLink -SourceBlob $projBlob -DestFile $projDest -Label "mmproj-$safeName (vision)"
                }
            } elseif (Test-Path -LiteralPath $projDest) {
                Remove-Item -LiteralPath $projDest -Force
                Write-Host "[PRUNE] Removed stale vision projector: mmproj-$safeName.gguf" -ForegroundColor Yellow
            }
        } catch {
            Write-Warning "Failed to process $($m.FullName): $_"
        }
    }

    # Prune orphaned folders in ollama-linked/ whose Ollama model was deleted.
    # Without this, NTFS keeps the deleted model's blob alive on disk via the remaining hardlink!
    if (Test-Path -LiteralPath $TargetRoot) {
        $existingDirs = Get-ChildItem -LiteralPath $TargetRoot -Directory -ErrorAction SilentlyContinue
        foreach ($dir in $existingDirs) {
            if (-not $activeModels.Contains($dir.Name)) {
                $sizeBytes = (Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
                $sizeGB = [math]::Round($sizeBytes / 1GB, 2)
                Remove-Item -LiteralPath $dir.FullName -Recurse -Force
                Write-Host "[PRUNE] Removed orphaned link folder: $($dir.Name) (freed up to $sizeGB GB if removed from Ollama)" -ForegroundColor Yellow
                $pruned++
            }
        }
    }

    Write-Host "`nDone. Newly linked: $linked | Re-linked: $relinked | Pruned orphaned: $pruned. Refresh LM Studio's 'My Models' tab if open." -ForegroundColor Cyan
}

function Sync-LMStudioToOllama {
    if (-not (Get-Command ollama -ErrorAction SilentlyContinue)) {
        Write-Error "Ollama CLI ('ollama') not found in PATH. Install Ollama or restart your terminal."
        exit 1
    }

    if (-not (Test-Path -LiteralPath $LMStudioModelsDir)) {
        Write-Error "LM Studio models directory not found at '$LMStudioModelsDir'."
        exit 1
    }

    if (-not (Test-SameDrive -PathA $OllamaModelsDir -PathB $LMStudioModelsDir)) {
        Write-Warning "Ollama dir ($OllamaModelsDir) and LM Studio dir ($LMStudioModelsDir) are on different drives."
        Write-Warning "Zero-copy hardlinking requires the same drive. Skipping LM Studio -> Ollama to avoid copying model files."
        return
    }

    $BlobsDir = Join-Path $OllamaModelsDir "blobs"
    if (-not (Test-Path -LiteralPath $BlobsDir)) {
        New-Item -ItemType Directory -Path $BlobsDir -Force | Out-Null
    }

    Write-Host "`n--- LM Studio -> Ollama (Zero-Copy) ---" -ForegroundColor Cyan
    Write-Host "Source: $LMStudioModelsDir"
    Write-Host "Blobs:  $BlobsDir`n"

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

    $ggufs = Get-ChildItem -LiteralPath $LMStudioModelsDir -Recurse -Filter "*.gguf" | Where-Object {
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

        Write-Host "[HASH]      Computing SHA-256 for $($g.Name)..." -ForegroundColor Cyan
        $sha256 = Get-StreamSha256 -FilePath $g.FullName
        $blobPath = Join-Path $BlobsDir "sha256-$sha256"

        # Pre-hardlink the LM Studio file into Ollama's blob store so `ollama create`
        # reuses the existing blob instead of copying gigabytes of weights.
        if (-not (Test-Path -LiteralPath $blobPath)) {
            New-Item -ItemType HardLink -Path $blobPath -Target $g.FullName | Out-Null
            Write-Host "[LINK]      Hardlinked blob sha256-$($sha256.Substring(0, 12))... (0 extra disk space)" -ForegroundColor Green
        } elseif (-not (Test-SameFile -PathA $g.FullName -PathB $blobPath)) {
            # Identical content already exists in Ollama's blob store -> deduplicate LM Studio file!
            $null = Set-ModelHardLink -SourceBlob $blobPath -DestFile $g.FullName -Label $g.Name
        }

        $modelfile = Join-Path $env:TEMP "Modelfile.$ollamaName"
        try {
            [System.IO.File]::WriteAllText($modelfile, "FROM `"$($g.FullName)`"`n", $utf8NoBom)
            Write-Host "[IMPORTING] $($g.Name) -> $ollamaName (reusing hardlinked blob)..." -ForegroundColor Cyan
            ollama create $ollamaName -f $modelfile
            if ($LASTEXITCODE -eq 0) {
                Write-Host "[OK]        Imported $ollamaName (0 extra disk space)" -ForegroundColor Green
                [void]$existing.Add($ollamaName)
            } else {
                Write-Warning "[FAIL] 'ollama create $ollamaName' exited with code $LASTEXITCODE"
            }
        } finally {
            Remove-Item -LiteralPath $modelfile -ErrorAction SilentlyContinue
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
