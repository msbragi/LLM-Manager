#!/bin/bash
# Strata engine — start action.
# Spec: docs/strata-integration-plan.md §3.2
# Usage: start.sh [model_id] [users]
#   - model_id given   → resolve pack args from the registry (strata_resolve_pack_args)
#   - model_id omitted → preset-only launch when STRATA_DEFAULT_PRESET is non-empty
# Exit codes: 0 success / 1 launch or readiness failed / 2 model or pack not found /
#             3 already running
# stdout: exactly one JSON envelope (via json_output); all logs go to stderr.

source "$(dirname "${BASH_SOURCE[0]}")/strata-api.sh"

MODEL_ID="${1:-}"
USERS="${2:-}"

# --- Argument validation ----------------------------------------------------
if [ -z "$MODEL_ID" ]; then
    if [ -z "${STRATA_DEFAULT_PRESET:-}" ]; then
        log_msg "ERROR" "usage: start.sh <model_id> [users] — or set STRATA_DEFAULT_PRESET for preset-only launch"
        json_output "error" "start" "strata" \
            "$(jq -cn --arg m "model_id required (or set STRATA_DEFAULT_PRESET for preset-only launch)" '{message: $m}')"
        exit "$EXIT_ERROR"
    fi
    # Preset-only launch: no registry entry — build the resolved payload from
    # STRATA_DEFAULT_PRESET plus the .ps1 defaults (matches strata-start-win.ps1).
    log_msg "INFO" "No model_id — preset-only launch with STRATA_DEFAULT_PRESET='${STRATA_DEFAULT_PRESET}'"
    RESOLVED=$(jq -cn \
        --arg preset "${STRATA_DEFAULT_PRESET}" \
        '{preset: $preset, model: "balanced", family: "", ple: "q4",
          vision: "off", effort: "low", context: "64k", parallel: 1,
          extra_params: {}, strata_model_id: $preset}') || {
        log_msg "ERROR" "Failed to build preset launch payload"
        json_output "error" "start" "strata" \
            "$(jq -cn '{message: "failed to build preset launch payload"}')"
        exit "$EXIT_ERROR"
    }
else
    # Registry launch: propagates EXIT_NOT_FOUND (2) for unknown models / missing pack.
    # strata_resolve_pack_args already logged the reason to stderr; emit the JSON envelope here.
    RESOLVED=$(strata_resolve_pack_args "$MODEL_ID" "$USERS")
    rc=$?
    if [ "$rc" -ne 0 ]; then
        log_msg "ERROR" "Could not resolve pack args for model '${MODEL_ID}' (exit $rc)"
        json_output "error" "start" "strata" \
            "$(jq -cn --arg m "model '${MODEL_ID}' not found or missing engines.strata pack (exit $rc)" '{message: $m}')"
        exit "$rc"
    fi
fi

# --- Already running? -------------------------------------------------------
if strata_running; then
    log_msg "WARN" "Strata is already running"
    json_output "error" "start" "strata" \
        "$(jq -cn '{state: "already_running", message: "Strata is already running"}')"
    exit "$EXIT_ALREADY_RUNNING"
fi

# --- Launch -----------------------------------------------------------------
# Capture rc directly after the call — `if ! cmd; then rc=$?` would always
# observe rc=0 because the negation resets $?.
strata_start_pack "$RESOLVED"
rc=$?
if [ "$rc" -ne 0 ]; then
    log_msg "ERROR" "strata launch failed (exit $rc)"
    json_output "error" "start" "strata" \
        "$(jq -cn --arg m "strata launch failed (exit $rc)" '{message: $m}')"
    exit "$rc"
fi

# --- Readiness polling ------------------------------------------------------
if ! strata_wait_ready; then
    log_msg "ERROR" "strata did not become ready"
    json_output "error" "start" "strata" \
        "$(jq -cn '{message: "strata did not become ready"}')"
    exit "$EXIT_ERROR"
fi

# --- Success ----------------------------------------------------------------
MODEL_NAME=$(jq -r '.strata_model_id // .model // "unknown"' <<< "$RESOLVED")
PARALLEL=$(jq -r '.parallel // 1' <<< "$RESOLVED")
CONTEXT=$(jq -r '.context // "64k"' <<< "$RESOLVED")
API_URL="http://${API_HOST}:${STRATA_PORT}/v1"

# Numeric guards so the JSON envelope stays valid even with odd config values
PORT_JSON="${STRATA_PORT:-0}"
[[ "$PORT_JSON" =~ ^[0-9]+$ ]] || PORT_JSON=0
[[ "$PARALLEL" =~ ^[0-9]+$ ]] || PARALLEL=1

log_msg "SUCCESS" "strata started: model='${MODEL_NAME}' parallel=${PARALLEL} context=${CONTEXT} url=${API_URL}"
json_output "success" "start" "strata" \
    "$(jq -cn \
        --arg model "$MODEL_NAME" \
        --argjson port "$PORT_JSON" \
        --argjson parallel "$PARALLEL" \
        --arg context "$CONTEXT" \
        --arg url "$API_URL" \
        '{state: "running", port: $port, model: $model, parallel: $parallel, context: $context, url: $url}')"
exit "$EXIT_SUCCESS"