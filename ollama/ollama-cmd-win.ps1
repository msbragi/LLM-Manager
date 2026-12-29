# Portable wrapper for ollama.exe on Windows.
# Sets portable OLLAMA_* environment variables so ollama never writes outside
# $ModelsDir, then forwards all remaining arguments verbatim to ollama.exe.
#
# Usage:
#   powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass `
#       -File ollama-cmd-win.ps1 <BinPath> <OllamaHost> <ModelsDir> [ollama args...]
#
# Intentionally omits a param() block so PowerShell never intercepts flags
# meant for ollama.exe (e.g. --version, --help, -v, -Verbose).

$ErrorActionPreference = "Stop"

if ($args.Count -lt 3 -or [string]::IsNullOrWhiteSpace($args[0])) {
    [Console]::Error.WriteLine("Usage: ollama-cmd-win.ps1 <BinPath> <OllamaHost> <ModelsDir> [ollama args...]")
    exit 1
}

$BinPath    = $args[0]
$OllamaHost = $args[1]
$ModelsDir  = $args[2]
$OllamaArgs = @()
if ($args.Count -gt 3) {
    $OllamaArgs = $args[3..($args.Count - 1)]
}

if (-not (Test-Path $BinPath)) {
    [Console]::Error.WriteLine("ollama.exe non trovato in: $BinPath")
    exit 1
}

$env:OLLAMA_HOST    = $OllamaHost
$env:OLLAMA_MODELS  = $ModelsDir
$env:OLLAMA_ORIGINS = "*"

& $BinPath @OllamaArgs
exit $LASTEXITCODE
