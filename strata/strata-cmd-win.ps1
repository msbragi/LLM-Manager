# Portable wrapper for strata.cmd on Windows.
# Sets all STRATA_* environment variables inside $StrataDir so strata never
# writes outside the portable installation directory, then forwards all
# remaining arguments verbatim to terminal\current\bin\strata.cmd.
#
# Usage:
#   powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass `
#       -File strata-cmd-win.ps1 <StrataDir> [strata args...]
#
# Intentionally omits a param() block so PowerShell never intercepts flags
# meant for strata.cmd (e.g. --help, --version, -Verbose, -Debug).

$ErrorActionPreference = "Stop"

if ($args.Count -lt 1 -or [string]::IsNullOrWhiteSpace($args[0])) {
    [Console]::Error.WriteLine("Usage: strata-cmd-win.ps1 <StrataDir> [strata args...]")
    exit 1
}

$StrataDir = $args[0]
$StrataArgs = @()
if ($args.Count -gt 1) {
    $StrataArgs = $args[1..($args.Count - 1)]
}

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

& $strataCmd @StrataArgs
exit $LASTEXITCODE
