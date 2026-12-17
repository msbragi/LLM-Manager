param(
    [string]$StrataDir  = $PSScriptRoot,
    [string]$ModelsDir  = (Join-Path (Split-Path $PSScriptRoot -Parent) "Models\Strata"),
    [string]$Preset     = "",
    [string]$Model      = "balanced",
    [string]$Family     = "qwen4-35b-a3b",
    [string]$Ple        = "q4",
    [string]$Context    = "64k",
    [int]$Parallel      = 1,
    [string]$Effort     = "low",
    [string]$Vision     = "off",
    [string]$Access     = "lan",
    [string]$Listen     = "",
    [int]$Port          = 8082,
    [string]$ApiKey     = "",
    [string]$SavePreset = "",
    [string]$ExtraParams = "",
    [switch]$NoTui,
    [switch]$Restart
)

$ErrorActionPreference = "Stop"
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

$argsList = @("launch")

if ($Preset) {
    $argsList += @("--preset", $Preset)
} else {
    $argsList += @(
        "--model",    $Model,
        "--family",   $Family,
        "--data-dir", $ModelsDir,
        "--ple",      $Ple,
        "--vision",   $Vision
    )
}

$argsList += @(
    "--context",  $Context,
    "--parallel", $Parallel.ToString(),
    "--effort",   $Effort,
    "--port",     $Port.ToString(),
    "--yes"
)

if ($Listen) {
    $argsList += @("--access", "address", "--listen", $Listen)
} else {
    $argsList += @("--access", $Access)
}

if ($Listen -or $Access -ne "local") {
    if ($ApiKey) {
        $argsList += @("--api-key", $ApiKey)
    } else {
        $argsList += "--no-api-key"
    }
}

if ($SavePreset) { $argsList += @("--save-preset", $SavePreset) }
if ($NoTui)      { $argsList += "--no-tui" }
if ($Restart)    { $argsList += "--restart" }

if ($ExtraParams) {
    # Split into tokens, respecting double-quoted strings (e.g. paths with spaces)
    $extraArgs = [regex]::Matches($ExtraParams, '"[^"]*"|[^\s]+') |
                 ForEach-Object { $_.Value.Trim('"') }
    $argsList += $extraArgs
}

& $strataCmd @argsList
exit $LASTEXITCODE
