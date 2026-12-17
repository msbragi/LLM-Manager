param(
    [string]$StrataDir = $PSScriptRoot,
    [string]$HostAddr  = "127.0.0.1",
    [int]$Port         = 8082,
    [string]$Preset    = ""
)

$ErrorActionPreference = "Continue"
$env:STRATA_DATA_DIR       = $StrataDir
$env:STRATA_HOME           = $StrataDir
$env:STRATA_COMPONENTS_DIR = Join-Path $StrataDir "components"
$env:STRATA_INSTALL_DIR    = Join-Path $StrataDir "install"
$env:STRATA_RUNTIME_DIR    = Join-Path $StrataDir "runtime"
$env:STRATA_STATE_DIR      = Join-Path $StrataDir "state"
$env:STRATA_PROFILE_DIR    = Join-Path $StrataDir "profiles"
$env:STRATA_SETTINGS_FILE  = Join-Path $StrataDir "settings.json"
$strataCmd = Join-Path $StrataDir "terminal\current\bin\strata.cmd"

if (-not (Test-Path $strataCmd)) {
    [Console]::Error.WriteLine("strata.cmd non trovato in: $strataCmd")
    exit 1
}

# 1. Rilascio pulito di VRAM e RAM pinnata prima dello stop
try {
    Invoke-RestMethod -Method Post -Uri "http://${HostAddr}:${Port}/unload" -TimeoutSec 5 | Out-Null
} catch {
    # Ignora se il server e' gia' fermo o su altro indirizzo
}

# 2. Stop pulito del processo gestito da Strata
$argsList = @("launch", "--stop")
if ($Preset) {
    $argsList += @("--preset", $Preset)
}

& $strataCmd @argsList
exit $LASTEXITCODE
