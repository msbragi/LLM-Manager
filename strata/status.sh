#!/bin/bash
# ============================================================================
# ENGINE STATUS - STRATA
# ============================================================================
# Provides status information for the Strata engine in JSON format.
# Spec: docs/strata-integration-plan.md §3.4
# stdout: exactly one valid JSON document (engine-status.sh jq empty gate);
# all informational output goes to stderr.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/strata-api.sh"

state="stopped"
port_status="not_listening"
models_loaded="[]"
models_running="[]"
health="{}"
api_host=""

log_msg "INFO" "Check if strata is running"

if strata_running; then
    state="running"
    port_status="listening"
    api_host="$API_HOST"

    # Best-effort enrichment — || true guards so a dead/dying server never
    # breaks JSON validity.
    log_msg "INFO" "Retrieve /health payload"
    health=$(strata_health | jq -c '.' 2>/dev/null) || health=""
    [ -n "$health" ] || health="{}"

    log_msg "INFO" "Retrieve all models in registry"
    models_loaded=$(strata_list_models) || models_loaded="[]"
    [ -n "$models_loaded" ] || models_loaded="[]"

    log_msg "INFO" "Retrieve all running models"
    models_running=$(strata_running_models) || models_running="[]"
    [ -n "$models_running" ] || models_running="[]"
fi

# Build the payload with jq (never raw string interpolation)
if [ "$state" = "running" ]; then
    data=$(jq -cn \
        --arg state "$state" \
        --arg port_status "$port_status" \
        --arg port "$STRATA_PORT" \
        --arg api_host "$api_host" \
        --argjson health "$health" \
        --argjson models_loaded "$models_loaded" \
        --argjson models_running "$models_running" \
        '{state: $state, port_status: $port_status, port: ($port | tonumber? // $port),
          api_host: $api_host, health: $health,
          models_loaded: $models_loaded, models_running: $models_running}')
else
    data=$(jq -cn \
        --arg state "$state" \
        --arg port_status "$port_status" \
        --arg port "$STRATA_PORT" \
        --argjson models_loaded "$models_loaded" \
        --argjson models_running "$models_running" \
        '{state: $state, port_status: $port_status, port: ($port | tonumber? // $port),
          models_loaded: $models_loaded, models_running: $models_running}')
fi

json_output "success" "status" "strata" "$data"
exit "$EXIT_SUCCESS"