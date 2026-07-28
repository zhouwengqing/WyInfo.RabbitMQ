param(
    [switch]$Rollback,
    [switch]$NoPush,
    [string]$Version = ""
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Set-Location $scriptDir

$ImageName = "mq-app"
$ContainerName = "zwq-testcases"
$MaxBackups = 3
$RegistryUrl = "47.106.235.211:5000"
$RegistryImage = "$RegistryUrl/zwq/$ImageName"

Write-Host ""
if ($Rollback) {
    Write-Host "==================================================="
    Write-Host "  ZWQ.TestCases - Docker Rollback"
    Write-Host "==================================================="
} else {
    Write-Host "==================================================="
    Write-Host "  ZWQ.TestCases - Docker Deploy"
    Write-Host "==================================================="
}
Write-Host ""

# Check Docker
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = "Continue"
$null = docker info 2>&1
$dockerOk = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = $prevEAP
if (-not $dockerOk) {
    Write-Host "[ERROR] Docker is not running, please start Docker Desktop first" -ForegroundColor Red
    Read-Host "Press Enter to exit"
    exit 1
}

# Check .env
$envFile = Join-Path $scriptDir ".env"
if (-not (Test-Path $envFile)) {
    Write-Host "[WARN] .env not found, creating default..." -ForegroundColor Yellow
    @"
# Docker 本机环境配置（每台机器路径可能不同，按需修改）
CLIP_MODEL_DIR=D:/SW/Tools/clip-onnx
IMAGE_DIR=D:/Images
APP_ENV=Docker

# Registry 认证（deploy.ps1 推送前自动登录）
REGISTRY_USER=zwq
REGISTRY_PASSWORD=your_password_here
"@ | Out-File -FilePath $envFile -Encoding UTF8
    Write-Host "      Created: $envFile" -ForegroundColor DarkGray
    Write-Host "      Please check paths and registry password!" -ForegroundColor Yellow
    Write-Host ""
}

# Read registry credentials from .env (use .NET API for reliable UTF-8 reading)
$registryUser = ""
$registryPassword = ""
if (Test-Path $envFile) {
    $envContent = [System.IO.File]::ReadAllText($envFile, [System.Text.Encoding]::UTF8)
    foreach ($line in $envContent.Split("`n")) {
        $line = $line.Trim()
        if ($line -match '^\s*REGISTRY_USER=(.+)$') {
            $registryUser = $Matches[1].Trim()
        } elseif ($line -match '^\s*REGISTRY_PASSWORD=(.+)$') {
            $registryPassword = $Matches[1].Trim()
        }
    }
}

# ── Helper: list backup tags sorted by time (newest first) ──
function Get-BackupTags {
    docker images "$ImageName" --format "{{.Tag}}" 2>$null |
        Where-Object { $_ -match '^backup-\d{8}-\d{4}$' } |
        Sort-Object -Descending
}

# ── Helper: keep only $MaxBackups, remove older ones ──
function Remove-OldBackups {
    $tags = Get-BackupTags
    if ($tags.Count -gt $MaxBackups) {
        $toRemove = $tags[$MaxBackups..($tags.Count - 1)]
        foreach ($tag in $toRemove) {
            Write-Host "      Removing old backup: $tag" -ForegroundColor DarkGray
            docker rmi "${ImageName}:${tag}" 2>$null | Out-Null
        }
    }
}

# ══════════════════════════════════════════════════
#  ROLLBACK MODE
# ══════════════════════════════════════════════════
if ($Rollback) {
    $backups = Get-BackupTags
    if ($backups.Count -eq 0) {
        Write-Host "[ERROR] No backup found, cannot rollback" -ForegroundColor Red
        Read-Host "Press Enter to exit"
        exit 1
    }

    $latestBackup = $backups[0]
    Write-Host "Rolling back to: $latestBackup" -ForegroundColor Yellow
    Write-Host ""

    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    Write-Host "[1/2] Stopping current container..." -ForegroundColor Cyan
    docker stop $ContainerName 2>$null | Out-Null
    docker rm $ContainerName 2>$null | Out-Null

    Write-Host "[2/2] Restoring from backup..." -ForegroundColor Cyan
    docker tag "${ImageName}:${latestBackup}" "${ImageName}:latest"
    docker-compose up -d app
    if ($LASTEXITCODE -ne 0) {
        Write-Host "[ERROR] Rollback failed" -ForegroundColor Red
        Read-Host "Press Enter to exit"
        exit 1
    }

    Write-Host ""
    Write-Host "Waiting for app to start..." -ForegroundColor DarkGray
    $ready = $false
    for ($i = 1; $i -le 15; $i++) {
        Start-Sleep -Seconds 1
        try {
            $r = Invoke-WebRequest -Uri "http://localhost:8080/api/textsearch/stats" -UseBasicParsing -TimeoutSec 2
            if ($r.StatusCode -eq 200) { $ready = $true; break }
        } catch {
            Write-Host "  ... ($i s)" -ForegroundColor DarkGray
        }
    }

    $totalSec = [math]::Round($sw.Elapsed.TotalSeconds)
    Write-Host ""
    if ($ready) {
        Write-Host "[OK] Rollback done in ${totalSec}s" -ForegroundColor Green
    } else {
        Write-Host "[WARN] App not ready, check logs: docker-compose logs -f app" -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host "  Available backups: $($backups -join ', ')" -ForegroundColor DarkGray
    Write-Host ""
    Read-Host "Press Enter to close"
    exit 0
}

# ══════════════════════════════════════════════════
#  DEPLOY MODE
# ══════════════════════════════════════════════════
$sw = [System.Diagnostics.Stopwatch]::StartNew()

# ── Step 1: Backup current image ──
$currentImage = docker inspect "${ImageName}:latest" --format "{{.Id}}" 2>$null
if ($currentImage) {
    $timestamp = Get-Date -Format "yyyyMMdd-HHmm"
    $backupTag = "backup-$timestamp"
    Write-Host "[1/5] Backing up current image -> $backupTag" -ForegroundColor Cyan
    docker tag "${ImageName}:latest" "${ImageName}:${backupTag}"
    Remove-OldBackups
} else {
    Write-Host "[1/5] No existing image, skip backup" -ForegroundColor DarkGray
}
Write-Host ""

# ── Step 2: Build new image (old container still running) ──
Write-Host "[2/5] Building new image (--no-cache)..." -ForegroundColor Cyan
$buildStart = Get-Date
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = "Continue"
docker-compose build --no-cache app
$buildExit = $LASTEXITCODE
$ErrorActionPreference = $prevEAP
if ($buildExit -ne 0) {
    Write-Host ""
    Write-Host "[ERROR] Build failed" -ForegroundColor Red
    Read-Host "Press Enter to exit"
    exit 1
}
$buildSec = [math]::Round(((Get-Date) - $buildStart).TotalSeconds)
Write-Host "      Build done in ${buildSec}s" -ForegroundColor DarkGray
# Ensure local tag points to the freshly built image
docker tag "${RegistryImage}:latest" "${ImageName}:latest" 2>$null
Write-Host ""

# ── Step 3: Push to Registry (HTTPS with self-signed cert) ──
$pushOk = $false
if (-not $NoPush) {
    $versionTag = if ($Version) { $Version } else { Get-Date -Format "yyyyMMdd_HHmm" }

    # Login to Registry
    if ($registryUser -and $registryPassword -and $registryPassword -ne "your_password_here") {
        Write-Host "[3/5] Pushing to Registry ($RegistryUrl)..." -ForegroundColor Cyan
        $prevEAP = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $registryPassword | docker login $RegistryUrl -u $registryUser --password-stdin 2>$null | Out-Null
        $ErrorActionPreference = $prevEAP
    } else {
        Write-Host "[3/5] Pushing to Registry ($RegistryUrl)..." -ForegroundColor Cyan
        Write-Host "      [WARN] No registry credentials in .env" -ForegroundColor Yellow
    }
    Write-Host "      Tags: latest, $versionTag" -ForegroundColor DarkGray
    $pushStart = Get-Date

    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = "Continue"

    # Push latest
    docker tag "${ImageName}:latest" "${RegistryImage}:latest"
    docker push "${RegistryImage}:latest"
    if ($LASTEXITCODE -eq 0) {
        $pushOk = $true
        # Push version tag
        docker tag "${ImageName}:latest" "${RegistryImage}:${versionTag}"
        docker push "${RegistryImage}:${versionTag}" 2>$null | Out-Null
        # Push git commit hash
        $commitHash = (git rev-parse --short HEAD 2>$null).Trim()
        if ($commitHash) {
            docker tag "${ImageName}:latest" "${RegistryImage}:${commitHash}"
            docker push "${RegistryImage}:${commitHash}" 2>$null | Out-Null
        }
        $pushSec = [math]::Round(((Get-Date) - $pushStart).TotalSeconds)
        Write-Host "      Pushed in ${pushSec}s" -ForegroundColor DarkGray
    } else {
        Write-Host ""
        Write-Host "[ERROR] Push to Registry failed!" -ForegroundColor Red
        Write-Host "        Server and other machines will NOT get this update." -ForegroundColor Red
        Write-Host ""
        $ErrorActionPreference = $prevEAP
        Read-Host "Press Enter to exit"
        exit 1
    }
    $ErrorActionPreference = $prevEAP
    Write-Host ""
} else {
    Write-Host "[3/5] Push skipped (-NoPush)" -ForegroundColor DarkGray
    Write-Host ""
}

# ── Step 4: Pull from Registry & swap ──
Write-Host "[4/5] Switching container..." -ForegroundColor Cyan
$swapStart = Get-Date

# Always use locally built image (already tagged as mq-app:latest in Step 2)
# Registry push was for other machines, no need to pull back
$env:APP_IMAGE = "${ImageName}:latest"
if ($pushOk) {
    Write-Host "      Using locally built image (registry synced)" -ForegroundColor DarkGray
} else {
    Write-Host "      Using locally built image (-NoPush)" -ForegroundColor Yellow
}

$prevEAP2 = $ErrorActionPreference
$ErrorActionPreference = "Continue"
docker-compose up -d --force-recreate --remove-orphans app
$exitCode = $LASTEXITCODE
$ErrorActionPreference = $prevEAP2
if ($exitCode -ne 0) {
    Write-Host ""
    Write-Host "[ERROR] Failed to start" -ForegroundColor Red
    Read-Host "Press Enter to exit"
    exit 1
}
$swapSec = [math]::Round(((Get-Date) - $swapStart).TotalSeconds)
Write-Host "      Switched in ${swapSec}s" -ForegroundColor DarkGray
Write-Host ""

# ── Step 5: Clean dangling images ──
Write-Host "[5/5] Cleaning dangling images..." -ForegroundColor Cyan
$ErrorActionPreference = "Continue"
docker image prune -f 2>$null | Out-Null
$ErrorActionPreference = "Stop"
Write-Host ""

# ── Health check ──
Write-Host "Waiting for app to start..." -ForegroundColor DarkGray
$ready = $false
for ($i = 1; $i -le 15; $i++) {
    Start-Sleep -Seconds 1
    try {
        $r = Invoke-WebRequest -Uri "http://localhost:8080/api/textsearch/stats" -UseBasicParsing -TimeoutSec 2
        if ($r.StatusCode -eq 200) { $ready = $true; break }
    } catch {
        Write-Host "  ... ($i s)" -ForegroundColor DarkGray
    }
}

$totalSec = [math]::Round($sw.Elapsed.TotalSeconds)
Write-Host ""

if ($ready) {
    Write-Host "[OK] Deploy done in ${totalSec}s (downtime ~${swapSec}s)" -ForegroundColor Green
} else {
    Write-Host "[WARN] App not ready yet, check logs: docker-compose logs -f app" -ForegroundColor Yellow
}

# Show available backups
$backups = Get-BackupTags
if ($backups.Count -gt 0) {
    Write-Host ""
    Write-Host "  Available backups: $($backups -join ', ')" -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "==================================================="
Write-Host "  Swagger:   http://localhost:8080"
Write-Host "  Qdrant:    http://localhost:6333/dashboard"
Write-Host "  Registry:  http://${RegistryUrl}"
Write-Host ""
Write-Host "  Tags:      tags.bat"
Write-Host "  Rollback:  deploy.bat rollback"
Write-Host "  Version:   deploy.bat -Version 20260625_1.0"
Write-Host "  No push:   deploy.bat -NoPush"
Write-Host "  Logs:      docker-compose logs -f app"
Write-Host "  Stop:      docker-compose down"
Write-Host "==================================================="
Write-Host ""
Read-Host "Press Enter to close"
