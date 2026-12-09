#!/bin/bash
# ============================================================================
# ENGINE STOP - STRATA
# ============================================================================
# Stops the Strata server (POST /unload + launch --stop via strata-stop-win.ps1)
# Usage: stop.sh
# Spec: docs/strata-integration-plan.md §3.3

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/strata-api.sh"

log_msg "INFO" "Check if strata is running"

if ! strata_running; then
    log_msg "WARN" "strata is not running"
    json_output "success" "stop" "strata" \
        '{"state":"stopped","message":"Strata is not running"}'
    exit "$EXIT_NOT_RUNNING"
fi

log_msg "INFO" "Stopping strata"
if ! strata_stop; then
    # Still up after strata_stop's internal polling — optional stop_process
    # fallback (like ollama_stop) before giving up.
    log_msg "WARN" "strata did not stop cleanly; trying stop_process fallback"
    stop_process "strata" || true
    sleep 2
    if strata_running; then
        json_output "error" "stop" "strata" \
            "$(jq -cn --arg port "$STRATA_PORT" \
                '{state:"running", port:($port | tonumber? // $port), message:"Strata is still running after stop"}')"
        exit "$EXIT_ERROR"
    fi
fi

json_output "success" "stop" "strata" \
    "$(jq -cn --arg port "$STRATA_PORT" \
        '{state:"stopped", port:($port | tonumber? // $port), message:"Strata stopped and memory released"}')"
exit "$EXIT_SUCCESS"