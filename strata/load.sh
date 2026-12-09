#!/bin/bash
# Strata engine — load action.
# Spec: docs/strata-integration-plan.md §3.5
# Usage: load.sh <model_id> [users]
#   Single-pack semantics (D4): load = restart with this pack.
# Exit codes: 0 success / 1 stop, launch or readiness failed / 2 model or pack
#             not found / 3 never emitted (already-running is handled by
#             stop+restart, same shape as llama/load.sh)
# stdout: exactly one JSON envelope (via json_output); all logs go to stderr.

source "$(dirname "${BASH_SOURCE[0]}")/strata-api.sh"

MODEL_ID="${1:-}"
USERS="${2:-}"

# --- Argument validation ----------------------------------------------------
if [ -z "$MODEL_ID" ]; then
    log_msg "ERROR" "usage: load.sh <model_id> [users]"
    json_output "error" "load" "strata" \
        "$(jq -cn --arg m "model_id required" '{message: $m}')"
    exit "$EXIT_ERROR"
fi

# --- Resolve pack args (propagates EXIT_NOT_FOUND (2) for unknown model /
#     missing engines.strata pack; reason already logged by the resolver) ----
RESOLVED=$(strata_resolve_pack_args "$MODEL_ID" "$USERS")
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "Could not resolve pack args for model '${MODEL_ID}' (exit $rc)"
    json_output "error" "load" "strata" \
        "$(jq -cn --arg m "model '${MODEL_ID}' not found or missing engines.strata pack (exit $rc)" '{message: $m}')"
    exit "$rc"
fi

# --- Restart if needed (plan §3.5: stop+start shape) -------------------------
if strata_running; then
    log_msg "WARN" "Strata is already running — restart required to load the new pack"
    strata_stop
    rc=$?
    if [ "$rc" -ne 0 ]; then
        log_msg "ERROR" "strata stop failed (exit $rc)"
        json_output "error" "load" "strata" \
            "$(jq -cn --arg m "failed to stop strata before load (exit $rc)" '{message: $m}')"
        exit "$rc"
    fi
fi

# --- Launch -----------------------------------------------------------------
# Capture rc directly — never `if ! cmd; then rc=$?` (the negation resets $?).
strata_start_pack "$RESOLVED"
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "strata launch failed (exit $rc)"
    json_output "error" "load" "strata" \
        "$(jq -cn --arg m "strata launch failed (exit $rc)" '{message: $m}')"
    exit "$rc"
fi

strata_wait_ready
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "strata did not become ready"
    json_output "error" "load" "strata" \
        "$(jq -cn '{message: "strata did not become ready"}')"
    exit "$EXIT_ERROR"
fi

# --- Success ----------------------------------------------------------------
MODEL_NAME=$(jq -r '.strata_model_id // .model // "unknown"' <<< "$RESOLVED")

# Numeric guard so the JSON envelope stays valid even with odd config values
PORT_JSON="${STRATA_PORT:-0}"
[[ "$PORT_JSON" =~ ^[0-9]+$ ]] || PORT_JSON=0

log_msg "SUCCESS" "strata loaded: model='${MODEL_NAME}' port=${STRATA_PORT}"
json_output "success" "load" "strata" \
    "$(jq -cn \
        --arg model "$MODEL_NAME" \
        --argjson port "$PORT_JSON" \
        '{model: $model, status: "loaded", port: $port}')"
exit "$EXIT_SUCCESS"