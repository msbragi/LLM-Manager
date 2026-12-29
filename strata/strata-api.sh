#!/bin/bash
# Strata API library — source this file from strata scripts; requires engine-common.sh and load_config()
# Spec: docs/strata-integration-plan.md §3.1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../engine-common.sh"
load_config
API_HOST=$(get_api_host) || exit "$EXIT_ERROR"

# Low-level REST call to /<endpoint>; returns raw curl output
strata_api_call() {
    local endpoint="$1" method="${2:-GET}" payload="${3:-}"
    local url="http://${API_HOST}:${STRATA_PORT}/${endpoint}"
    if [ "$method" = "GET" ]; then
        curl -s --connect-timeout 3 "$url"
    else
        curl -s -X "$method" -H "Content-Type: application/json" --connect-timeout 3 "$url" -d "$payload"
    fi
}

# Returns 0 if the Strata server is up and healthy, 1 otherwise.
# Robust check: /health must report status=="ok" AND service=="strata"
# (schema verified live — see plan Q1).
strata_running() {
    # Normalized to 0/1: empty or non-JSON responses (server down) make jq -e
    # exit 4/5, which the if-statement folds into a clean "not running".
    if strata_api_call "health" "GET" 2>/dev/null \
        | jq -e '.status == "ok" and .service == "strata"' >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# Returns the raw /health JSON (for status.sh enrichment)
strata_health() {
    strata_api_call "health" "GET"
}

# Returns a compact JSON array of model IDs known to the server (GET /v1/models).
# Defaults to [] when the endpoint is unavailable.
strata_list_models() {
    local out
    out=$(strata_api_call "v1/models" "GET" | jq -c '[.data[]?.id // empty]' 2>/dev/null) || out=""
    if [ -n "$out" ]; then
        printf '%s\n' "$out"
    else
        printf '[]\n'
    fi
}

# Returns a compact JSON array of currently loaded model IDs.
# Primary source: /v1/models entries with .status.value == "loaded" (plan Q2).
# Fallback: /health with .loaded == true + .model. Defaults to [].
strata_running_models() {
    local raw ids model
    raw=$(strata_api_call "v1/models" "GET") || raw=""
    ids=$(jq -c '[.data[]? | select(.status.value == "loaded") | .id]' <<< "$raw" 2>/dev/null) || ids=""
    # An empty array "[]" means /v1/models had no loaded entries — that must
    # still fall back to /health (plan Q2); only a non-empty array short-circuits.
    if [ -n "$ids" ] && [ "$ids" != "[]" ]; then
        printf '%s\n' "$ids"
        return 0
    fi
    model=$(strata_health | jq -r 'select(.loaded == true) | .model // empty' 2>/dev/null) || model=""
    if [ -n "$model" ]; then
        jq -cn --arg m "$model" '[$m]'
    else
        printf '[]\n'
    fi
}

# Unloads the model from the Strata server (POST /unload, plan Q5).
# Args: [model_id] — when given, sent as {"model": "<id>"}; otherwise a bare
# POST like strata-stop-win.ps1 does (best-effort VRAM release before stop).
strata_unload() {
    local payload=""
    [ -n "${1:-}" ] && payload=$(jq -cn --arg model "$1" '{model: $model}')
    strata_api_call "unload" "POST" "$payload"
}

# Resolves Strata pack arguments for a model.
# Runs resolve_model_params (config precedence incl. CLI users), then merges the
# engines.strata block from engine-models.json.
# Args: model_id, [cli_users]
# Output: compact JSON {preset, model, family, ple, vision, effort, context,
#         parallel, extra_params, strata_model_id}
#         parallel = resolved users (CLI/registry precedence, D5); context is the
#         per-launch value from engines.strata.context (not base_ctx * users).
# Exit: 0 ok, 1 error, 2 model or engines.strata block not found
strata_resolve_pack_args() {
    local model_id="$1"
    local cli_users="${2:-}"

    if [ -z "$model_id" ]; then
        log_msg "ERROR" "strata_resolve_pack_args: model_id is required"
        return "$EXIT_ERROR"
    fi

    # Resolved common params; propagates EXIT_NOT_FOUND (2) for unknown models
    local resolved
    resolved=$(resolve_model_params "$model_id" "strata" "$cli_users") || return $?

    # Extract the engines.strata block (required for strata launches)
    local raw strata_block
    raw=$(get_model_config "$model_id")
    strata_block=$(jq -c '.engines.strata // empty' <<< "$raw")
    if [ -z "$strata_block" ]; then
        log_msg "ERROR" "No engines.strata block for model '$model_id'"
        return "$EXIT_NOT_FOUND"
    fi

    jq -c -n \
        --argjson resolved "$resolved" \
        --argjson strata "$strata_block" \
        '{
            preset:          ($strata.preset // ""),
            model:           ($strata.model // ""),
            family:          ($strata.family // ""),
            ple:             ($strata.ple // ""),
            vision:          ($strata.vision // ""),
            effort:          ($strata.effort // ""),
            context:         ($strata.context // "64k"),
            parallel:        ($resolved.users // $strata.parallel // 1),
            extra_params:    ($strata.extra_params // {}),
            strata_model_id: ($strata.strata_model_id // $resolved.model_id)
        }'
}

# Launches a Strata pack via the PowerShell wrapper (WSL) — detached, logged.
# Args: resolved_json (output of strata_resolve_pack_args)
# Exit: 0 launched, 1 error, 2 Linux native launch (not implemented, D8)
strata_start_pack() {
    local resolved="$1"

    if ! jq -e . >/dev/null 2>&1 <<< "$resolved"; then
        log_msg "ERROR" "strata_start_pack: invalid resolved JSON"
        return "$EXIT_ERROR"
    fi

    local log_file="$SCRIPT_DIR/../$LOG_DIR/strata.log"
    mkdir -p "$SCRIPT_DIR/../$LOG_DIR"

    local preset model family ple vision effort context parallel extra_params
    preset=$(jq -r '.preset // ""' <<< "$resolved")
    model=$(jq -r '.model // ""' <<< "$resolved")
    family=$(jq -r '.family // ""' <<< "$resolved")
    ple=$(jq -r '.ple // ""' <<< "$resolved")
    vision=$(jq -r '.vision // ""' <<< "$resolved")
    effort=$(jq -r '.effort // ""' <<< "$resolved")
    context=$(jq -r '.context // "64k"' <<< "$resolved")
    parallel=$(jq -r '.parallel // 1' <<< "$resolved")
    extra_params=$(jq -c '.extra_params // {}' <<< "$resolved")

    log_msg "INFO" "strata pack: preset='$preset' model='$model' family='$family' ple='$ple' vision='$vision' effort='$effort' context='$context' parallel='$parallel' extra_params='$extra_params'"

    if [ "$OS_TYPE" = "wsl" ]; then
        # Bind mapping (plan §2.1): ""/0.0.0.0 -> -Access lan;
        # 127.0.0.1 -> -Access local; any other IP -> -Listen <ip>
        local net_args=()
        case "${STRATA_BIND:-}" in
            "" | "0.0.0.0") net_args+=(-Access lan) ;;
            "127.0.0.1")    net_args+=(-Access local) ;;
            *)              net_args+=(-Listen "$STRATA_BIND") ;;
        esac

        # extra_params JSON object -> single string for -ExtraParams.
        # Boolean semantics match llama/start.sh: true -> key only, false -> omit,
        # else key + value. Values containing whitespace are double-quoted:
        # strata-start-win.ps1 splits with '"[^"]*"|[^\s]+' and trims quotes, so
        # quoted tokens survive.
        local extra_args_str=""
        if [ "$extra_params" != "{}" ] && [ "$extra_params" != "null" ]; then
            extra_args_str=$(jq -r 'to_entries
                | map(
                    if .value == true then .key
                    elif .value == false then empty
                    elif (.value | tostring | test("\\s")) then "\(.key) \"\(.value | tostring)\""
                    else "\(.key) \(.value | tostring)"
                    end)
                | join(" ")' <<< "$extra_params")
        fi

        local ps_args=(
            -NoLogo -NoProfile -ExecutionPolicy Bypass
            -File "$(wslpath -w "$SCRIPT_DIR/strata-start-win.ps1")"
            -StrataDir "$(wslpath -w "$STRATA_DIR")"
            -ModelsDir "$(wslpath -w "$STRATA_MODELS_DIR")"
        )
        if [ -n "$preset" ]; then
            # Preset mode: the only launch mode (skips all pack flags in .ps1)
            ps_args+=(-Preset "$preset")
        else
            [ -n "$model" ]  && ps_args+=(-Model "$model")
            [ -n "$family" ] && ps_args+=(-Family "$family")
            [ -n "$ple" ]    && ps_args+=(-Ple "$ple")
            [ -n "$vision" ] && ps_args+=(-Vision "$vision")
        fi
        [ -n "$context" ]  && ps_args+=(-Context "$context")
        [ -n "$parallel" ] && ps_args+=(-Parallel "$parallel")
        [ -n "$effort" ]   && ps_args+=(-Effort "$effort")
        ps_args+=(-Port "$STRATA_PORT")
        ps_args+=("${net_args[@]}")
        [ -n "$extra_args_str" ] && ps_args+=(-ExtraParams "$extra_args_str")
        ps_args+=(-NoTui)

        log_msg "INFO" "Launching strata: powershell.exe ${ps_args[*]}"
        powershell.exe "${ps_args[@]}" >> "$log_file" 2>&1 &
        log_msg "INFO" "strata launcher started (PID $!, log: $log_file)"
        return "$EXIT_SUCCESS"
    fi

    # Linux native (plan D8): Strata targets Windows/ROCm — try find_binary and
    # fail fast with a clear error unless a native strata binary is found.
    # (The nohup branch is added later if a Linux build ships; only this file
    # needs to change — D8.)
    if ! find_binary "strata" >/dev/null 2>&1; then
        log_msg "ERROR" "strata binary not found — native Linux launch unavailable (see docs/strata-integration-plan.md D8)"
        return "$EXIT_NOT_FOUND"
    fi
    log_msg "ERROR" "strata binary found, but native Linux nohup launch is not implemented yet (see docs/strata-integration-plan.md D8)"
    return "$EXIT_NOT_FOUND"
}

# Polls strata_running until the server is healthy or attempts are exhausted.
# Args: [attempts] [sleep_seconds] — defaults from STRATA_START_ATTEMPTS /
#       STRATA_START_SLEEP (env-overridable, like llama/start.sh)
# Exit: 0 ready, 1 not ready
strata_wait_ready() {
    local attempts="${1:-${STRATA_START_ATTEMPTS:-45}}"
    local sleep_s="${2:-${STRATA_START_SLEEP:-4}}"
    local i
    for ((i = 1; i <= attempts; i++)); do
        if strata_running; then
            log_msg "INFO" "strata is ready (attempt $i/$attempts)"
            return "$EXIT_SUCCESS"
        fi
        log_msg "INFO" "Waiting for strata... ($i/$attempts)"
        sleep "$sleep_s"
    done
    log_msg "ERROR" "strata did not become ready within $((attempts * sleep_s))s"
    return "$EXIT_ERROR"
}

# Stops the Strata server.
# Args: [preset] — optional, forwarded to strata-stop-win.ps1 -Preset
# WSL: runs strata-stop-win.ps1 in the foreground (logged to $LOG_DIR/strata.log),
#      then polls strata_running for shutdown. Linux: stop_process/pkill fallback.
# Exit: 0 stopped, 4 not running, 1 error
strata_stop() {
    local preset="${1:-}"

    if ! strata_running; then
        log_msg "WARN" "strata is not running"
        return "$EXIT_NOT_RUNNING"
    fi

    local log_file="$SCRIPT_DIR/../$LOG_DIR/strata.log"
    mkdir -p "$SCRIPT_DIR/../$LOG_DIR"

    if [ "$OS_TYPE" = "wsl" ]; then
        local ps_args=(
            -NoLogo -NoProfile -ExecutionPolicy Bypass
            -File "$(wslpath -w "$SCRIPT_DIR/strata-stop-win.ps1")"
            -StrataDir "$(wslpath -w "$STRATA_DIR")"
            -HostAddr "127.0.0.1"
            -Port "$STRATA_PORT"
        )
        [ -n "$preset" ] && ps_args+=(-Preset "$preset")

        log_msg "INFO" "Stopping strata: powershell.exe ${ps_args[*]}"
        powershell.exe "${ps_args[@]}" >> "$log_file" 2>&1
    else
        log_msg "INFO" "Stopping strata via stop_process"
        stop_process "strata"
    fi

    # Poll for shutdown (strata launch --stop can take a moment)
    local i
    for ((i = 1; i <= 15; i++)); do
        if ! strata_running; then
            log_msg "INFO" "strata stopped"
            return "$EXIT_SUCCESS"
        fi
        sleep 1
    done
    log_msg "ERROR" "strata still running after stop"
    return "$EXIT_ERROR"
}