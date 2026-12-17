<#
.SYNOPSIS
    Clean, self-contained Windows installer/updater for Strata inside a single engine directory.

.DESCRIPTION
    Installs (or updates) Strata Terminal + the GPU-matched signed Engine into -StrataDir
    (default: C:\ai\engines\Strata) by anchoring all STRATA_* environment variables BEFORE
    running the official installer, avoiding AppData pollution. Never touches Models\Strata.

.EXAMPLE
    .\strata-install-win.ps1
    .\strata-install-win.ps1 -StrataDir "C:\ai\engines\Strata" -Clean
    .\strata-install-win.ps1 -UpdateOnly
#>
param(
    [string]$StrataDir = "C:\ai\engines\Strata",
    [string]$Feed      = "https://github.com/Niko1221/Strata/releases/latest/download",
    [string]$Backend   = "",
    [switch]$Clean,
    [switch]$UpdateOnly,
    [switch]$NoPath
)

$ErrorActionPreference = "Stop"

$StrataDir = $StrataDir.TrimEnd('\')
$Feed      = $Feed.TrimEnd('/')

Write-Host "=== Strata Clean Installer ===" -ForegroundColor Cyan
Write-Host "Target directory : $StrataDir"
Write-Host "Release feed     : $Feed"

# 1. Optional cleanup of legacy AppData folders (never touches Models\Strata)
if ($Clean) {
    Write-Host "`n[1/4] Cleaning legacy AppData leftovers..." -ForegroundColor Yellow
    $legacyPaths = @(
        (Join-Path $env:LOCALAPPDATA "Strata"),
        (Join-Path $env:APPDATA "Strata")
    )
    foreach ($p in $legacyPaths) {
        if ($p -and (Test-Path $p)) {
            Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "  Removed: $p"
        }
    }
    $dumps = Join-Path $env:LOCALAPPDATA "CrashDumps\strata.exe.*.dmp"
    Remove-Item -Path $dumps -Force -ErrorAction SilentlyContinue
} else {
    Write-Host "`n[1/4] Skipping AppData cleanup (pass -Clean to remove legacy AppData\Strata)."
}

# 2. Anchor ALL STRATA_* directories to $StrataDir BEFORE running install.ps1
#    (Persisted to User environment + applied to current session)
Write-Host "`n[2/4] Configuring STRATA_* environment variables (User + Session)..." -ForegroundColor Cyan
New-Item -ItemType Directory -Path $StrataDir -Force | Out-Null

$strataVars = [ordered]@{
    STRATA_DATA_DIR       = $StrataDir
    STRATA_HOME           = $StrataDir
    STRATA_COMPONENTS_DIR = (Join-Path $StrataDir "components")
    STRATA_INSTALL_DIR    = (Join-Path $StrataDir "install")
    STRATA_RUNTIME_DIR    = (Join-Path $StrataDir "runtime")
    STRATA_STATE_DIR      = (Join-Path $StrataDir "state")
    STRATA_PROFILE_DIR    = (Join-Path $StrataDir "profiles")
    STRATA_SETTINGS_FILE  = (Join-Path $StrataDir "settings.json")
}

foreach ($key in $strataVars.Keys) {
    $val = $strataVars[$key]
    [Environment]::SetEnvironmentVariable($key, $val, "User")
    Set-Item -Path "Env:$key" -Value $val
    Write-Host ("  {0,-22} = {1}" -f $key, $val)
}

if ($NoPath) {
    $env:STRATA_NO_PATH = "1"
} else {
    Remove-Item -Path "Env:STRATA_NO_PATH" -ErrorAction SilentlyContinue
}

# 3. Install Strata Terminal via official signed installer (auto-detects architecture)
$strataCmd = Join-Path $StrataDir "terminal\current\bin\strata.cmd"

if (-not $UpdateOnly) {
    Write-Host "`n[3/4] Installing Strata Terminal from $Feed/install.ps1 ..." -ForegroundColor Cyan
    $env:STRATA_FEED = $Feed
    try {
        $installerScript = Invoke-RestMethod -TimeoutSec 120 -Uri "$Feed/install.ps1"
        Invoke-Expression $installerScript
    } finally {
        Remove-Item -Path "Env:STRATA_FEED" -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "`n[3/4] -UpdateOnly set: skipping install.ps1."
}

if (-not (Test-Path $strataCmd)) {
    [Console]::Error.WriteLine("ERROR: strata.cmd not found at $strataCmd")
    exit 1
}

# 4. Fetch & verify the GPU-matched signed Engine into $StrataDir\components
Write-Host "`n[4/4] Fetching/updating signed Engine (auto-detects GPU)..." -ForegroundColor Cyan
$updateArgs = @("update", "--feed", $Feed)
if ($Backend) {
    $updateArgs += @("--backend", $Backend)
}

& $strataCmd @updateArgs
if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine("ERROR: 'strata update' exited with code $LASTEXITCODE")
    exit $LASTEXITCODE
}

# Final verification summary
Write-Host "`n=== Installation Summary ===" -ForegroundColor Green
Write-Host "Terminal CLI     : $strataCmd"

$versionFile = Join-Path $StrataDir "terminal\current\VERSION"
if (Test-Path $versionFile) {
    Write-Host "Terminal Version : $((Get-Content $versionFile -Raw).Trim())"
}

$engines = @(Get-ChildItem -Path (Join-Path $StrataDir "components") -Recurse -Filter "strata.exe" -ErrorAction SilentlyContinue)
if ($engines.Count -gt 0) {
    foreach ($e in $engines) {
        Write-Host "Engine Binary    : $($e.FullName)"
    }
} else {
    Write-Host "Engine Binary    : (none found yet; shape engines download on first model launch)" -ForegroundColor Yellow
}

$localAppDataExists   = Test-Path (Join-Path $env:LOCALAPPDATA "Strata")
$roamingAppDataExists = Test-Path (Join-Path $env:APPDATA "Strata")
Write-Host "AppData\Local    : $(if ($localAppDataExists) { 'present (runtime/procs only)' } else { 'clean' })"
Write-Host "AppData\Roaming  : $(if ($roamingAppDataExists) { 'present' } else { 'clean' })"
Write-Host "`nDone. Open a new terminal (or call $strataCmd) to use Strata." -ForegroundColor Green
