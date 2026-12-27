#!/bin/bash
# ============================================================================
# ENGINE START - LLAMA
# ============================================================================
# Start llama-server with model
# Usage: start.sh <model_id> [users]
#
# Unlike Ollama, llama-server loads the model at startup

# Get script directory and source common utilities
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/llama-api.sh"

# Parse arguments
MODEL_ID="${1:-}"
CLI_USERS="${2:-}"

if [ -z "$MODEL_ID" ]; then
    log_msg "ERROR" "Model ID required for llama-server"
    json_output "error" "start" "llama" '{"message":"Model ID is required. Usage: start llama <model_id> [users]"}'
    exit $EXIT_ERROR
fi

# Prevent starting a second llama-server when one is already listening on LLAMA_PORT
if llama_running; then
    CURRENT_MODEL=$(curl -sSf --max-time 2 "http://${API_HOST}:${LLAMA_PORT}/v1/models" 2>/dev/null | jq -r '.data[0].id // .models[0].name // empty' 2>/dev/null || true)
    if [ -n "$CURRENT_MODEL" ]; then
        MSG="llama-server is already running on port ${LLAMA_PORT} (loaded: ${CURRENT_MODEL}). Stop it first with: engine-run.sh stop llama"
    else
        MSG="llama-server is already running on port ${LLAMA_PORT}. Stop it first with: engine-run.sh stop llama"
    fi
    log_msg "WARN" "$MSG"
    DATA=$(jq -cn --arg state "running" --argjson port "$LLAMA_PORT" --arg current_model "$CURRENT_MODEL" --arg message "$MSG" \
        '{state: $state, port: $port, current_model: $current_model, message: $message}')
    json_output "error" "start" "llama" "$DATA"
    exit $EXIT_ALREADY_RUNNING
fi

# Get model configuration and resolve standardized parameters
MODEL_CONFIG=$(get_model_config "$MODEL_ID")

if [ -z "$MODEL_CONFIG" ]; then
    log_msg "ERROR" "Model $MODEL_ID not found in manifest"
    json_output "error" "start" "llama" "{\"message\":\"Model not found in configuration\"}"
    exit $EXIT_NOT_FOUND
fi

RESOLVED_PARAMS=$(resolve_model_params "$MODEL_ID" "llama" "$CLI_USERS")
rc=$?
if [ $rc -ne 0 ]; then
    json_output "error" "start" "llama" "{\"message\":\"Failed to resolve parameters for model: $MODEL_ID\"}"
    exit $rc
fi

USERS=$(jq -r '.users' <<< "$RESOLVED_PARAMS")
CTX_BASE=$(jq -r '.base_ctx' <<< "$RESOLVED_PARAMS")
MAX_CTX=$(jq -r '.max_ctx' <<< "$RESOLVED_PARAMS")
GPU_LAYERS=$(jq -r '.gpu_layers' <<< "$RESOLVED_PARAMS")
KV_CACHE=$(jq -r '.kv_cache' <<< "$RESOLVED_PARAMS")
FLASH_ATTN=$(jq -r '.flash_attention' <<< "$RESOLVED_PARAMS")
THINKING=$(jq -r '.thinking' <<< "$RESOLVED_PARAMS")
TOOLS=$(jq -r '.tools' <<< "$RESOLVED_PARAMS")
TTL=$(jq -r '.ttl' <<< "$RESOLVED_PARAMS")
TTL_SECONDS=$(jq -r '.ttl_seconds' <<< "$RESOLVED_PARAMS")
MMPROJ_FILE=$(jq -r '.mmproj_file' <<< "$RESOLVED_PARAMS")

echo "→ Starting llama-server with model: $MODEL_ID (users: $USERS)..." >&2

# Extract GGUF filename
GGUF_FILENAME=$(echo "$MODEL_CONFIG" | jq -r '.file_name')

# Find GGUF file
GGUF_PATH=$(find_gguf "$GGUF_FILENAME" "$MODELS_ROOT")
if [ -z "$GGUF_PATH" ]; then
    log_msg "ERROR" "GGUF file not found: $GGUF_FILENAME"
    json_output "error" "start" "llama" "{\"message\":\"GGUF file not found: $GGUF_FILENAME\"}"
    exit $EXIT_NOT_FOUND
fi

# Find llama-server binary
BIN_PATH=$(find_binary "llama-server")
if [ -z "$BIN_PATH" ]; then
    log_msg "ERROR" "llama-server binary not found"
    json_output "error" "start" "llama" "{\"message\":\"Binary not found\"}"
    exit $EXIT_NOT_FOUND
fi

BIN_DIR=$(dirname "$BIN_PATH")
BIN_FILE=$(basename "$BIN_PATH")

echo "→ Binary: $BIN_PATH" >&2
echo "→ Context: ${CTX_BASE} x ${USERS} users = ${MAX_CTX}" >&2

# Probe supported optional flags once (safe across llama.cpp versions)
LLAMA_HELP=$("$BIN_PATH" --help 2>&1 || true)

has_extra_param() {
    jq -e --arg k "$1" '.extra_params | has($k)' <<< "$RESOLVED_PARAMS" >/dev/null 2>&1
}

# Check for draft model (optional, for speculative decoding)
DRAFT_PATTERN=$(echo "$MODEL_CONFIG" | jq -r '.engines.llama.draft_pattern // empty')
DRAFT_TOKENS=$(echo "$MODEL_CONFIG" | jq -r '.engines.llama.draft_tokens // 5')

if [ -n "$DRAFT_PATTERN" ]; then
    echo "→ Searching for draft model: $DRAFT_PATTERN" >&2
    DRAFT_PATH=$(find "$MODELS_ROOT" -type f -iname "*${DRAFT_PATTERN}*.gguf" -print -quit 2>/dev/null)
    
    if [ -n "$DRAFT_PATH" ]; then
        echo "→ Found draft model: $DRAFT_PATH" >&2
        USE_DRAFT=true
    else
        echo "→ Draft model not found, continuing without speculative decoding" >&2
        USE_DRAFT=false
    fi
else
    USE_DRAFT=false
fi

# Check for multimodal projector (optional, for vision/multimodal models)
# Search near the GGUF first (same dir, then parent model dir) before falling back to MODELS_ROOT
USE_MMPROJ=false
if [ -n "$MMPROJ_FILE" ]; then
    GGUF_DIR=$(dirname "$GGUF_PATH")
    GGUF_PARENT=$(dirname "$GGUF_DIR")
    MMPROJ_PATH=$(find_gguf "$MMPROJ_FILE" "$GGUF_DIR")
    if [ -z "$MMPROJ_PATH" ] && [[ "$GGUF_PARENT" == "$MODELS_ROOT"/* ]]; then
        MMPROJ_PATH=$(find_gguf "$MMPROJ_FILE" "$GGUF_PARENT")
    fi
    if [ -z "$MMPROJ_PATH" ]; then
        MMPROJ_PATH=$(find_gguf "$MMPROJ_FILE" "$MODELS_ROOT")
    fi
    if [ -n "$MMPROJ_PATH" ]; then
        echo "→ Found mmproj: $MMPROJ_PATH" >&2
        USE_MMPROJ=true
    else
        echo "→ mmproj file not found: $MMPROJ_FILE, starting without vision support" >&2
    fi
fi

# Convert paths and prepare arguments
if [ "$OS_TYPE" == "wsl" ]; then
    MODEL_PATH=$(wslpath -w "$GGUF_PATH")
    [ "$USE_DRAFT" = true ] && DRAFT_PATH=$(wslpath -w "$DRAFT_PATH")
    [ "$USE_MMPROJ" = true ] && MMPROJ_PATH=$(wslpath -w "$MMPROJ_PATH")
else
    MODEL_PATH="$GGUF_PATH"
fi

MODEL_ALIAS=$(echo "$MODEL_CONFIG" | jq -r '.model_id')

# Build unified arguments array
ARGS=(
    "--alias" "$MODEL_ALIAS:latest"
    "--model" "$MODEL_PATH"
    "--host" "${LLAMA_BIND:-0.0.0.0}"
    "--port" "$LLAMA_PORT"
    "--ctx-size" "$MAX_CTX"
    "--parallel" "$USERS"
    "--n-gpu-layers" "$GPU_LAYERS"
    "--cont-batching"
)

# Standardized KV cache quantization
if [ -n "$KV_CACHE" ]; then
    has_extra_param "-ctk" || has_extra_param "--cache-type-k" || ARGS+=("-ctk" "$KV_CACHE")
    has_extra_param "-ctv" || has_extra_param "--cache-type-v" || ARGS+=("-ctv" "$KV_CACHE")
fi

# Standardized Flash Attention (auto-detect boolean vs value syntax)
if [ "$FLASH_ATTN" = "true" ] && ! has_extra_param "--flash-attn" && ! has_extra_param "-fa"; then
    if printf '%s\n' "$LLAMA_HELP" | grep -Eq -- '(--flash-attn|-fa)[^[:cntrl:]]*(on\|off|\[on|auto)'; then
        ARGS+=("--flash-attn" "on")
    elif [ -z "$LLAMA_HELP" ] || printf '%s\n' "$LLAMA_HELP" | grep -q -- '--flash-attn'; then
        ARGS+=("--flash-attn")
    else
        log_msg "WARN" "llama-server does not advertise --flash-attn; skipping"
    fi
fi

# Standardized Thinking / Reasoning control
if ! has_extra_param "--reasoning"; then
    case "$THINKING" in
        off|on)
            ARGS+=("--reasoning" "$THINKING")
            ;;
        auto|"")
            ;;
        *)
            log_msg "WARN" "Unrecognized thinking mode '$THINKING'; skipping --reasoning"
            ;;
    esac
fi

# Standardized Tool Calling support
if [ "$TOOLS" = "true" ] && ! has_extra_param "--jinja"; then
    ARGS+=("--jinja")
fi

# Standardized Idle TTL (guarded by --help check for older llama-server builds)
if [ "$TTL_SECONDS" -gt 0 ] && ! has_extra_param "--sleep-idle-seconds"; then
    if printf '%s\n' "$LLAMA_HELP" | grep -q -- '--sleep-idle-seconds'; then
        ARGS+=("--sleep-idle-seconds" "$TTL_SECONDS")
    else
        log_msg "WARN" "llama-server does not support --sleep-idle-seconds; skipping TTL ($TTL)"
    fi
fi

if [ "$USE_DRAFT" = true ]; then
    ARGS+=("--model-draft" "$DRAFT_PATH" "--draft" "$DRAFT_TOKENS" "--n-gpu-layers-draft" "99")
fi

if [ "$USE_MMPROJ" = true ]; then
    ARGS+=("--mmproj" "$MMPROJ_PATH")
fi

# ============================================================================
# EXTRA PARAMETERS INTEGRATION (Key-Value Object Parser)
# ============================================================================
# Safely unpacks resolved '.extra_params' object into the ARGS array (wins over defaults)
while IFS= read -r arg; do
    if [ -n "$arg" ]; then
        ARGS+=("$arg")
    fi
done < <(jq -r '.extra_params | to_entries[]? |
          if .value == true then .key
          elif .value == false then empty
          else (.key, (.value | tostring)) end' <<< "$RESOLVED_PARAMS")
# ============================================================================

# Start the server

cd "$BIN_DIR"
if [ "$OS_TYPE" == "wsl" ]; then
    log_msg "INFO" "Starting llama-server from WSL via PowerShell..."
    
    # Build PowerShell command string: Quote only if it contains spaces or backslashes, but NOT if it's a flag
    PS_ARGS=""
    for arg in "${ARGS[@]}"; do
        if [[ "$arg" == -* ]]; then
            PS_ARGS="$PS_ARGS $arg"
        elif [[ "$arg" == *" "* ]] || [[ "$arg" == *"\\"* ]]; then
            PS_ARGS="$PS_ARGS \"$arg\""
        else
            PS_ARGS="$PS_ARGS $arg"
        fi
    done
    
    script_file="llama-serve.ps1"
    cat > "$script_file" <<EOFPS
& ".\\$BIN_FILE" $PS_ARGS
exit \$LASTEXITCODE
EOFPS
    powershell.exe -ExecutionPolicy Bypass -File "$script_file" >> "$SCRIPT_DIR/../$LOG_DIR/llama.log" 2>&1 &
    START_RESULT=$?
else
    log_msg "INFO" "Starting llama-server natively on Linux..."
    nohup ./"$BIN_FILE" "${ARGS[@]}" >> "$SCRIPT_DIR/../$LOG_DIR/llama.log" 2>&1 &
    START_RESULT=$?
fi

if [ $START_RESULT -ne 0 ]; then
    log_msg "ERROR" "Failed to start llama-server"
    json_output "error" "start" "llama" "{\"message\":\"Failed to execute start command\"}"
    exit $EXIT_ERROR
fi

# Wait for process to start
echo "→ Waiting for server to start..." >&2
max_attempts="${LLAMA_START_ATTEMPTS:-15}"
sleep_interval="${LLAMA_START_SLEEP:-4}"
attempts=0
while [ $attempts -lt "$max_attempts" ] && ! llama_running; do
    sleep "$sleep_interval"; (( attempts++ ))
done

# Check if process is running
if ! llama_running; then
    log_msg "ERROR" "llama-server failed to start"
    json_output "error" "start" "llama" "{\"message\":\"Process did not start. Check logs.\"}"
    exit $EXIT_ERROR
fi

log_msg "OK" "llama-server started successfully (PORT: $LLAMA_PORT)"
json_output "success" "start" "llama" "{\"state\":\"running\",\"port\":$LLAMA_PORT,\"message\":\"Server running on port: $LLAMA_PORT.\"}"
exit $EXIT_SUCCESS
