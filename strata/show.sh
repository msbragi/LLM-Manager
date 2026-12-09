#!/bin/bash
# Strata engine — show action.
# Spec: docs/strata-integration-plan.md §3.7
# Usage: show.sh <model_id>
#   Registry lookup (EXIT_NOT_FOUND if absent) → require running server →
#   GET /v1/models, select the entry whose id equals
#   engines.strata.strata_model_id (fallback: first entry), emit merged info.
# Exit codes: 0 success / 1 server down / 2 unknown model
# stdout: exactly one JSON envelope (via json_output); all logs go to stderr.
# Note: payload built with jq -n --argjson (never string interpolation) —
#       unlike ollama/show.sh which has a latent quoting bug.

source "$(dirname "${BASH_SOURCE[0]}")/strata-api.sh"

MODEL_ID="${1:-}"

# --- Argument validation ----------------------------------------------------
if [ -z "$MODEL_ID" ]; then
    log_msg "ERROR" "usage: show.sh <model_id>"
    json_output "error" "show" "strata" \
        "$(jq -cn --arg m "model_id required" '{message: $m}')"
    exit "$EXIT_ERROR"
fi

# --- Registry lookup (EXIT_NOT_FOUND (2) if absent or pack missing) ----------
RESOLVED=$(strata_resolve_pack_args "$MODEL_ID")
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "Could not resolve pack args for model '${MODEL_ID}' (exit $rc)"
    json_output "error" "show" "strata" \
        "$(jq -cn --arg m "model '${MODEL_ID}' not found or missing engines.strata pack (exit $rc)" '{message: $m}')"
    exit "$rc"
fi

# --- Require a running server -------------------------------------------------
# Capture rc directly — never `if ! cmd; then rc=$?` (the negation resets $?).
strata_running
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "Strata server is not running"
    json_output "error" "show" "strata" \
        "$(jq -cn '{message: "strata server is not running"}')"
    exit "$EXIT_ERROR"
fi

# --- Select the /v1/models entry ------------------------------------------------
SMID=$(jq -r '.strata_model_id // empty' <<< "$RESOLVED")
LIST=$(strata_api_call "v1/models" "GET")
if ! jq -e . >/dev/null 2>&1 <<< "$LIST"; then
    log_msg "ERROR" "Failed to read /v1/models from the strata server"
    json_output "error" "show" "strata" \
        "$(jq -cn '{message: "failed to read /v1/models from strata server"}')"
    exit "$EXIT_ERROR"
fi

ENTRY=$(jq -c --arg id "$SMID" '
    (.data // []) as $models
    | ($models | map(select(.id == $id)) | first) // $models[0] // empty
' <<< "$LIST")
if [ -z "$ENTRY" ]; then
    log_msg "ERROR" "Strata server reported no model entries"
    json_output "error" "show" "strata" \
        "$(jq -cn '{message: "strata server reported no models"}')"
    exit "$EXIT_ERROR"
fi

# --- Success --------------------------------------------------------------------
log_msg "SUCCESS" "strata show: model='${MODEL_ID}'"
json_output "success" "show" "strata" \
    "$(jq -cn \
        --arg model "$MODEL_ID" \
        --argjson info "$ENTRY" \
        '{model: $model, info: $info}')"
exit "$EXIT_SUCCESS"