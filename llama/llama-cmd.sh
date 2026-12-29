#!/bin/bash
# Portable CLI wrapper for llama.cpp tools (WSL -> Windows PowerShell, or native Linux).
# If the first argument is a binary name (does not start with '-'), resolves that
# tool (e.g. llama-cli, llama-bench, llama-quantize, llama-server); otherwise
# defaults to llama-server and forwards all arguments verbatim.
#
# Usage:
#   ./llama/llama-cmd.sh [tool] [args...]
#   ./engine-run.sh cmd llama [tool] [args...]
#   ./llama/llama-cmd.sh --wrapper-help

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../engine-common.sh"
load_config

if [ "${1:-}" = "--wrapper-help" ]; then
    cat >&2 <<EOF
Usage: $(basename "$0") [tool] [args...]

Portable passthrough wrapper for llama.cpp executables using engine.conf.
If [tool] is omitted or starts with '-', defaults to llama-server.

Current config:
  OS_TYPE  = ${OS_TYPE:-<unset>}
  BASE_DIR = ${BASE_DIR:-<unset>}

Examples:
  $(basename "$0") --version
  $(basename "$0") llama-server --help
  $(basename "$0") llama-cli --version
  $(basename "$0") llama-bench --help
EOF
    exit "$EXIT_SUCCESS"
fi

TOOL="llama-server"
if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
    TOOL="$1"
    shift
fi

BIN_PATH="$(find_binary "$TOOL" 2>/dev/null)" || {
    log_msg "ERROR" "llama.cpp binary not found: $TOOL"
    exit "$EXIT_NOT_FOUND"
}

if [ "$OS_TYPE" = "wsl" ]; then
    if ! command -v powershell.exe >/dev/null 2>&1; then
        log_msg "ERROR" "powershell.exe not found in PATH (OS_TYPE=wsl)"
        exit "$EXIT_NOT_FOUND"
    fi
    if ! command -v wslpath >/dev/null 2>&1; then
        log_msg "ERROR" "wslpath not found in PATH (OS_TYPE=wsl)"
        exit "$EXIT_NOT_FOUND"
    fi

    PS_SCRIPT="$SCRIPT_DIR/llama-cmd-win.ps1"
    if [ ! -f "$PS_SCRIPT" ]; then
        log_msg "ERROR" "PowerShell wrapper not found: $PS_SCRIPT"
        exit "$EXIT_NOT_FOUND"
    fi

    WIN_PS_SCRIPT="$(wslpath -w "$PS_SCRIPT")" || exit "$EXIT_ERROR"
    WIN_BIN_PATH="$(wslpath -w "$BIN_PATH")" || exit "$EXIT_ERROR"

    exec powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass \
        -File "$WIN_PS_SCRIPT" "$WIN_BIN_PATH" "$@"
fi

BIN_DIR="$(dirname "$BIN_PATH")"
export LD_LIBRARY_PATH="${BIN_DIR}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

exec "$BIN_PATH" "$@"
