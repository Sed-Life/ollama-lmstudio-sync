<#
.SYNOPSIS
    Share GGUF models between Ollama and LM Studio on Windows.
    - OllamaToLMStudio: Creates a hardlink (0 extra disk space) in LM Studio's models folder.
    - LMStudioToOllama: Imports LM Studio .gguf files into Ollama using `ollama create`.
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("OllamaToLMStudio", "LMStudioToOllama")]
    [string]$Direction
)

$OllamaModelsDir = Join-Path $env:USERPROFILE ".ollama\models"
$LMStudioModelsDir = Join-Path $env:USERPROFILE ".lmstudio\models"

if ($Direction -eq "OllamaToLMStudio") {
    $ManifestRoot = Join-Path $OllamaModelsDir "manifests"
    $BlobsDir = Join-Path $OllamaModelsDir "blobs"
    $TargetRoot = Join-Path $LMStudioModelsDir "ollama-linked"

    if (-not (Test-Path $ManifestRoot)) {
        Write-Error "Ollama manifests directory not found at $ManifestRoot"
        exit 1
    }

    $Manifests = Get-ChildItem -Path $ManifestRoot -Recurse -File
    foreach ($m in $Manifests) {
        try {
            $json = Get-Content $m.FullName -Raw | ConvertFrom-Json
            $modelLayer = $json.layers | Where-Object { $_.mediaType -eq "application/vnd.ollama.image.model" } | Select-Object -First 1
            if (-not $modelLayer) { continue }

            $blobName = $modelLayer.digest -replace ":", "-"
            $blobPath = Join-Path $BlobsDir $blobName
            if (-not (Test-Path $blobPath)) { continue }

            $modelName = $m.Directory.Name
            $tagName = $m.Name
            $safeName = "$modelName-$tagName" -replace "[^a-zA-Z0-9._-]", "_"
            $destDir = Join-Path $TargetRoot $safeName
            $destFile = Join-Path $destDir "$safeName.gguf"

            if (Test-Path $destFile) {
                Write-Host "[SKIP] Already linked: $safeName" -ForegroundColor DarkGray
                continue
            }

            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
            New-Item -ItemType HardLink -Path $destFile -Target $blobPath | Out-Null
            Write-Host "[OK] Linked $safeName -> $destFile (0 extra disk space)" -ForegroundColor Green
        } catch {
            Write-Warning "Failed to process $($m.FullName): $_"
        }
    }
}
elseif ($Direction -eq "LMStudioToOllama") {
    if (-not (Test-Path $LMStudioModelsDir)) {
        Write-Error "LM Studio models directory not found at $LMStudioModelsDir"
        exit 1
    }

    $ggufs = Get-ChildItem -Path $LMStudioModelsDir -Recurse -Filter "*.gguf" | Where-Object {
        $_.Name -notlike "*mmproj*" -and $_.FullName -notlike "*\ollama-linked\*"
    }

    foreach ($g in $ggufs) {
        $ollamaName = ($g.BaseName.ToLower() -replace "[^a-z0-9._-]", "-")
        $modelfile = Join-Path $env:TEMP "Modelfile.$ollamaName"
        "FROM `"$($g.FullName)`"" | Out-File -Encoding ascii $modelfile

        Write-Host "[IMPORTING] $($g.Name) -> ollama model '$ollamaName'..." -ForegroundColor Cyan
        ollama create $ollamaName -f $modelfile
        Remove-Item $modelfile -ErrorAction SilentlyContinue
    }
}
