param(
    [string]$StrataDir = $PSScriptRoot,
    [string]$HostAddr  = "127.0.0.1",
    [int]$Port         = 8082,
    [string]$Preset    = ""
)

$ErrorActionPreference = "Continue"
$env:STRATA_DATA_DIR = $StrataDir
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
