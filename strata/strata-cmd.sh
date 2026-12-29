#!/bin/bash
# Portable CLI wrapper for strata.cmd (WSL -> Windows PowerShell, or native Linux).
# Reads STRATA_DIR and OS_TYPE from engine.conf, configures portable STRATA_*
# env vars, and forwards all arguments verbatim to strata.cmd without altering
# stdout/stderr or exit code.
#
# Usage:
#   ./strata/strata-cmd.sh [strata args...]
#   ./strata/strata-cmd.sh --wrapper-help
#
# Examples:
#   ./strata/strata-cmd.sh --version
#   ./strata/strata-cmd.sh --help
#   ./strata/strata-cmd.sh doctor
#   ./strata/strata-cmd.sh models
#   ./strata/strata-cmd.sh preset list

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../engine-common.sh"
load_config

if [ "${1:-}" = "--wrapper-help" ]; then
    cat >&2 <<EOF
Usage: $(basename "$0") [strata args...]

Portable passthrough wrapper for strata.cmd using STRATA_DIR from engine.conf.
All arguments (including --help, --version, subcommands) are forwarded verbatim.

Current config:
  OS_TYPE    = ${OS_TYPE:-<unset>}
  STRATA_DIR = ${STRATA_DIR:-<unset>}

Examples:
  $(basename "$0") --version
  $(basename "$0") doctor
  $(basename "$0") models
  $(basename "$0") launch --help
EOF
    exit "$EXIT_SUCCESS"
fi

if [ -z "${STRATA_DIR:-}" ]; then
    log_msg "ERROR" "STRATA_DIR is not configured in engine.conf"
    exit "$EXIT_ERROR"
fi

if [ "$OS_TYPE" = "wsl" ]; then
    if ! command -v powershell.exe >/dev/null 2>&1; then
        log_msg "ERROR" "powershell.exe not found in PATH (OS_TYPE=wsl)"
        exit "$EXIT_NOT_FOUND"
    fi
    if ! command -v wslpath >/dev/null 2>&1; then
        log_msg "ERROR" "wslpath not found in PATH (OS_TYPE=wsl)"
        exit "$EXIT_NOT_FOUND"
    fi

    PS_SCRIPT="$SCRIPT_DIR/strata-cmd-win.ps1"
    if [ ! -f "$PS_SCRIPT" ]; then
        log_msg "ERROR" "PowerShell wrapper not found: $PS_SCRIPT"
        exit "$EXIT_NOT_FOUND"
    fi

    WIN_PS_SCRIPT="$(wslpath -w "$PS_SCRIPT")" || exit "$EXIT_ERROR"
    WIN_STRATA_DIR="$(wslpath -w "$STRATA_DIR")" || exit "$EXIT_ERROR"

    exec powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass \
        -File "$WIN_PS_SCRIPT" "$WIN_STRATA_DIR" "$@"
fi

# Native Linux fallback: export the same portable STRATA_* environment variables
STRATA_BIN="$(find_binary "strata" 2>/dev/null)" || {
    log_msg "ERROR" "strata binary not found (OS_TYPE=${OS_TYPE:-linux})"
    exit "$EXIT_NOT_FOUND"
}

export STRATA_DATA_DIR="$STRATA_DIR"
export STRATA_HOME="$STRATA_DIR"
export STRATA_COMPONENTS_DIR="$STRATA_DIR/components"
export STRATA_INSTALL_DIR="$STRATA_DIR/install"
export STRATA_RUNTIME_DIR="$STRATA_DIR/runtime"
export STRATA_STATE_DIR="$STRATA_DIR/state"
export STRATA_PROFILE_DIR="$STRATA_DIR/profiles"
export STRATA_SETTINGS_FILE="$STRATA_DIR/settings.json"

exec "$STRATA_BIN" "$@"
