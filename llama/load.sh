#!/bin/bash
# ============================================================================
# ENGINE LOAD - LLAMA
# ============================================================================
# Load a new model (stop + start with model path)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/llama-api.sh"

MODEL_ID="$1"
if [ -z "$MODEL_ID" ]; then
    log_msg "ERROR" "Model id required"
    json_output "error" "load" "llama" '{"message":"Model id is required"}'
    exit $EXIT_ERROR
fi

"$SCRIPT_DIR/stop.sh" >/dev/null
EXIT_CODE=$?
if [ $EXIT_CODE -ne 0 ]; then
    json_output "error" "load" "llama" '{"message":"Failed to stop existing llama-server before load"}'
    exit $EXIT_CODE
fi

"$SCRIPT_DIR/start.sh" "$@"
exit $?
