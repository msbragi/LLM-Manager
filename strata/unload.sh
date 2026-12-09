#!/bin/bash
# Strata engine — unload action.
# Spec: docs/strata-integration-plan.md §3.6
# Usage: unload.sh <model_id>
#   The model argument is validated against the registry for UX, but the
#   /unload endpoint is server-wide (plan Q5) — it releases the whole server.
# Exit codes: 0 success / 1 unload failed / 2 unknown model / 4 not running
# stdout: exactly one JSON envelope (via json_output); all logs go to stderr.

source "$(dirname "${BASH_SOURCE[0]}")/strata-api.sh"

MODEL_ID="${1:-}"

# --- Argument validation ----------------------------------------------------
if [ -z "$MODEL_ID" ]; then
    log_msg "ERROR" "usage: unload.sh <model_id>"
    json_output "error" "unload" "strata" \
        "$(jq -cn --arg m "model_id required" '{message: $m}')"
    exit "$EXIT_ERROR"
fi

# --- Registry lookup (UX validation; propagates EXIT_NOT_FOUND (2)) ---------
resolve_model_params "$MODEL_ID" "strata" "" >/dev/null 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "Model '${MODEL_ID}' not found in registry (exit $rc)"
    json_output "error" "unload" "strata" \
        "$(jq -cn --arg m "model '${MODEL_ID}' not found in registry (exit $rc)" '{message: $m}')"
    exit "$rc"
fi

# --- Require a running server -------------------------------------------------
# Capture rc directly — never `if ! cmd; then rc=$?` (the negation resets $?).
strata_running
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "WARN" "Strata is not running"
    json_output "error" "unload" "strata" \
        "$(jq -cn '{message: "strata is not running"}')"
    exit "$EXIT_NOT_RUNNING"
fi

# --- Unload (server-wide endpoint; the model id is informational) ------------
strata_unload "$MODEL_ID" >/dev/null
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "strata /unload request failed (exit $rc)"
    json_output "error" "unload" "strata" \
        "$(jq -cn --arg m "strata /unload request failed (exit $rc)" '{message: $m}')"
    exit "$EXIT_ERROR"
fi

# --- Best-effort confirmation (plan Q2/Q5): the model should be gone from the
#     loaded list. Non-fatal — the server may need a moment to release VRAM.
SMID=$(get_model_config "$MODEL_ID" | jq -r '.engines.strata.strata_model_id // empty' 2>/dev/null) || SMID=""
if [ -n "$SMID" ]; then
    still=$(strata_running_models | jq -c --arg m "$SMID" 'index($m) != null' 2>/dev/null) || still=""
    if [ "$still" = "true" ]; then
        log_msg "WARN" "model '${SMID}' still listed as loaded after /unload"
    fi
fi

# --- Success -----------------------------------------------------------------
log_msg "SUCCESS" "strata unload requested for model '${MODEL_ID}'"
json_output "success" "unload" "strata" \
    "$(jq -cn --arg model "$MODEL_ID" '{model: $model, status: "unloaded"}')"
exit "$EXIT_SUCCESS"