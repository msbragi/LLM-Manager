# Portable wrapper for llama.cpp executables on Windows.
# Prepends the binary's directory to PATH so portable DLLs (llama, ggml, ROCm,
# Vulkan) resolve cleanly without altering the caller's working directory, then
# forwards all remaining arguments verbatim to the target executable.
#
# Usage:
#   powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass `
#       -File llama-cmd-win.ps1 <BinPath> [llama args...]
#
# Intentionally omits a param() block so PowerShell never intercepts flags
# meant for llama.cpp binaries (e.g. --version, --help, -m, -v, -Verbose).

$ErrorActionPreference = "Stop"

if ($args.Count -lt 1 -or [string]::IsNullOrWhiteSpace($args[0])) {
    [Console]::Error.WriteLine("Usage: llama-cmd-win.ps1 <BinPath> [llama args...]")
    exit 1
}

$BinPath   = $args[0]
$LlamaArgs = @()
if ($args.Count -gt 1) {
    $LlamaArgs = $args[1..($args.Count - 1)]
}

if (-not (Test-Path $BinPath)) {
    [Console]::Error.WriteLine("Binario llama.cpp non trovato in: $BinPath")
    exit 1
}

$binDir = Split-Path -Path $BinPath -Parent
$env:PATH = "$binDir;$env:PATH"

& $BinPath @LlamaArgs
exit $LASTEXITCODE
