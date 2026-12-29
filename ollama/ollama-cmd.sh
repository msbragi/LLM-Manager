#!/bin/bash
# Portable CLI wrapper for ollama (WSL -> Windows PowerShell, or native Linux).
# Reads OS_TYPE, OLLAMA_BIND, OLLAMA_PORT, and MODELS_ROOT from engine.conf,
# exports portable OLLAMA_HOST / OLLAMA_MODELS, and forwards all arguments
# verbatim to the ollama binary without altering stdout/stderr or exit code.
#
# Usage:
#   ./ollama/ollama-cmd.sh [ollama args...]
#   ./engine-run.sh cmd ollama [ollama args...]
#   ./ollama/ollama-cmd.sh --wrapper-help

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../engine-common.sh"
load_config

# Resolve client host: 0.0.0.0/empty -> 127.0.0.1 for CLI requests
case "${OLLAMA_BIND:-}" in
    "" | "0.0.0.0") CLIENT_HOST="127.0.0.1" ;;
    *)              CLIENT_HOST="$OLLAMA_BIND" ;;
esac
OLLAMA_HOST_VAL="${CLIENT_HOST}:${OLLAMA_PORT:-11434}"

if [ "${1:-}" = "--wrapper-help" ]; then
    cat >&2 <<EOF
Usage: $(basename "$0") [ollama args...]

Portable passthrough wrapper for ollama using engine.conf settings.
All arguments (including --help, --version, subcommands) are forwarded verbatim.

Current config:
  OS_TYPE       = ${OS_TYPE:-<unset>}
  OLLAMA_HOST   = ${OLLAMA_HOST_VAL}
  OLLAMA_MODELS = ${MODELS_ROOT:-<unset>}

Examples:
  $(basename "$0") --version
  $(basename "$0") list
  $(basename "$0") ps
  $(basename "$0") show <model>
EOF
    exit "$EXIT_SUCCESS"
fi

if [ -z "${MODELS_ROOT:-}" ]; then
    log_msg "ERROR" "MODELS_ROOT is not configured in engine.conf"
    exit "$EXIT_ERROR"
fi

BIN_PATH="$(find_binary "ollama" 2>/dev/null)" || {
    log_msg "ERROR" "ollama binary not found"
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

    PS_SCRIPT="$SCRIPT_DIR/ollama-cmd-win.ps1"
    if [ ! -f "$PS_SCRIPT" ]; then
        log_msg "ERROR" "PowerShell wrapper not found: $PS_SCRIPT"
        exit "$EXIT_NOT_FOUND"
    fi

    WIN_PS_SCRIPT="$(wslpath -w "$PS_SCRIPT")" || exit "$EXIT_ERROR"
    WIN_BIN_PATH="$(wslpath -w "$BIN_PATH")" || exit "$EXIT_ERROR"
    WIN_MODELS_DIR="$(wslpath -w "$MODELS_ROOT")" || exit "$EXIT_ERROR"

    exec powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass \
        -File "$WIN_PS_SCRIPT" "$WIN_BIN_PATH" "$OLLAMA_HOST_VAL" "$WIN_MODELS_DIR" "$@"
fi

export OLLAMA_HOST="$OLLAMA_HOST_VAL"
export OLLAMA_MODELS="$MODELS_ROOT"
export OLLAMA_ORIGINS="*"

exec "$BIN_PATH" "$@"
