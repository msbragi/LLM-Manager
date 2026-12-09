#!/bin/bash
# ============================================================================
# COMMON UTILITIES - ENGINE FRAMEWORK
# ============================================================================
# Shared functions for all engine management scripts
# Handles: config loading, JSON output, logging, OS detection, system info
# ============================================================================

# Prevent double-sourcing
if [ -n "$ENGINE_COMMON_LOADED" ]; then
    return 0
fi
ENGINE_COMMON_LOADED=true

# Determine script directory (where engine-common.sh is located)
COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# LOGGING & OUTPUT
# ============================================================================

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Log message to stderr with optional color
log_msg() {
    local level="$1"
    local message="$2"
    local color=""
    
    case "$level" in
        "ERROR")   color=$RED ;;
        "SUCCESS") color=$GREEN ;;
        "WARN")    color=$YELLOW ;;
        "INFO")    color=$BLUE ;;
        *)         color=$NC ;;
    esac
    
    echo -e "${color}→ [$level] ${message}${NC}" >&2
}

# Output JSON response with consistent schema
# Args: status, action, engine, data
json_output() {
    local status="$1"
    local action="$2"
    local engine="$3"
    local data="$4"
    
    local timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    
    # data should be valid JSON object or string
    [ -z "$data" ] && data="{}"
    
    cat <<EOF
{
  "timestamp": "$timestamp",
  "status": "$status",
  "action": "$action",
  "engine": "$engine",
  "data": $data
}
EOF
}

# ============================================================================
# CONFIGURATION MANAGEMENT
# ============================================================================

# Load configuration from engine.conf
load_config() {
    local config_file="$COMMON_DIR/engine.conf"
    
    if [ ! -f "$config_file" ]; then
        log_msg "ERROR" "Configuration file not found: $config_file"
        return 1
    fi
    
    # Source the configuration file
    source "$config_file"
    
    # Verify critical variables are set
    if [ -z "$OS_TYPE" ] || [ -z "$BASE_DIR" ] || [ -z "$VALID_ENGINES" ]; then
        log_msg "ERROR" "Configuration incomplete: OS_TYPE, BASE_DIR, or VALID_ENGINES not set"
        return 1
    fi

    # On WSL, ensure Windows System32 tools (powershell.exe, taskkill.exe …) are in PATH
    if [ "$OS_TYPE" = "wsl" ]; then
        local win_sys32="${WIN_DIR}/System32"
        local win_ps="${WIN_DIR}/System32/WindowsPowerShell/v1.0"
        [[ ":$PATH:" != *":$win_sys32:"* ]] && export PATH="$PATH:$win_sys32"
        [[ ":$PATH:" != *":$win_ps:"* ]]    && export PATH="$PATH:$win_ps"
    fi

    log_msg "INFO" "Configuration loaded (OS: $OS_TYPE)"
    return 0
}

# ============================================================================
# OS & ENVIRONMENT DETECTION
# ============================================================================

# Detect operating system type
detect_os() {
    if grep -qi "microsoft" /proc/version 2>/dev/null; then
        echo "wsl"
    elif [ "$(uname -s)" = "Linux" ]; then
        echo "linux"
    else
        echo "unknown"
    fi
}

# Initialize OS_TYPE if not already set
if [ -z "$OS_TYPE" ]; then
    OS_TYPE=$(detect_os)
fi

# Get the appropriate API host based on OS type
get_api_host() {
    case "$OS_TYPE" in
        "wsl")
            local use_nat="${WSL_NAT:-}" mode="" gateway=""
            case "$use_nat" in
                true|false) ;;
                "")
                    mode=$(wslinfo --networking-mode 2>/dev/null) || mode=""
                    mode=$(printf '%s' "$mode" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
                    case "$mode" in
                        mirrored) use_nat=false ;;
                        nat) use_nat=true ;;
                        *)
                            log_msg "WARN" "Cannot detect WSL networking mode; falling back to NAT. Set WSL_NAT=true or false in engine.conf to override."
                            use_nat=true
                            ;;
                    esac
                    ;;
                *)
                    log_msg "ERROR" "Invalid WSL_NAT: expected true, false, or empty"
                    return 1
                    ;;
            esac

            if [ "$use_nat" = false ]; then
                echo "127.0.0.1"
                return 0
            fi

            # In NAT mode the Windows host is the IPv4 default gateway.
            gateway=$(ip -4 route show default 2>/dev/null | awk '{for (i=1; i<NF; i++) if ($i == "via") {print $(i+1); exit}}')
            if [ -z "$gateway" ]; then
                log_msg "ERROR" "Cannot determine the Windows host: no IPv4 default gateway found"
                return 1
            fi
            echo "$gateway"
            ;;
        *)
            echo "localhost"
            ;;
    esac
}

# ============================================================================
# FILE & BINARY UTILITIES
# ============================================================================

# Find a binary in the system or BASE_DIR
find_binary() {
    local binary="$1"

    # Try PATH first (works for both linux native and wsl .exe in PATH)
    if command -v "$binary" &>/dev/null; then
        command -v "$binary"
        return 0
    fi

    # Search BASE_DIR — on WSL also try .exe suffix
    local names=("$binary")
    [ "$OS_TYPE" = "wsl" ] && names+=("${binary}.exe")

    local name found
    for name in "${names[@]}"; do
        found=$(find "$BASE_DIR" -type f -name "$name" -executable 2>/dev/null | head -1)
        if [ -n "$found" ]; then
            echo "$found"
            return 0
        fi
    done

    log_msg "WARN" "Binary not found: $binary. Searched PATH for '$binary' and BASE_DIR='$BASE_DIR' recursively for: ${names[*]}. Check BASE_DIR in engine.conf."
    return 1
}

# Find GGUF model files matching pattern
find_gguf() {
    local pattern="$1"
    local search_dir="${2:-$MODELS_ROOT}"
    
    if [ ! -d "$search_dir" ]; then
        return 1
    fi
    
    find "$search_dir" -type f -name "$pattern" 2>/dev/null | head -1
}

# ============================================================================
# PROCESS MANAGEMENT
# ============================================================================

# Check if a process is running by name
is_process_running() {
    local process_name="$1"
    
    case "$OS_TYPE" in
        "wsl")
            # Use tasklist on Windows via WSL
            tasklist.exe 2>/dev/null | grep -qi "$process_name" && return 0
            ;;
        "linux"|*)
            # Use pgrep on Linux
            pgrep -f "$process_name" >/dev/null 2>&1 && return 0
            ;;
    esac
    
    return 1
}

# Stop/kill a process by name
stop_process() {
    local process_name="$1"
    
    case "$OS_TYPE" in
        "wsl")
            # Use taskkill on Windows
            taskkill.exe /IM "$process_name.exe" /F >/dev/null 2>&1
            ;;
        "linux"|*)
            # Use pkill on Linux
            pkill -f "$process_name" >/dev/null 2>&1
            ;;
    esac
    
    return 0
}

# ============================================================================
# JSON & DATA UTILITIES
# ============================================================================

# Read model configuration from engine-models.json
get_model_config() {
    local model_id="$1"
    local config_file="$COMMON_DIR/engine-models.json"
    
    if [ ! -f "$config_file" ]; then
        return 1
    fi
    
    jq --arg id "$model_id" '.[] | select(.model_id == $id)' "$config_file" 2>/dev/null
}

# Convert a TTL duration string (e.g. 30m, 2h, 90s, 0, -1, 120) to seconds.
# Returns -1 for infinite ("-1"), 0 for immediate ("0"), or a positive integer.
ttl_to_seconds() {
    local raw="${1:-}"
    local trimmed
    trimmed=$(printf '%s' "$raw" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')

    if [ -z "$trimmed" ]; then
        log_msg "ERROR" "Invalid TTL: empty value"
        return 1
    fi

    if [ "$trimmed" = "-1" ]; then
        echo "-1"
        return 0
    fi

    if [[ "$trimmed" =~ ^([0-9]+)([smh]?)$ ]]; then
        local num=$((10#${BASH_REMATCH[1]}))
        local unit="${BASH_REMATCH[2]}"
        case "$unit" in
            ""|s) echo "$num" ;;
            m)    echo $((num * 60)) ;;
            h)    echo $((num * 3600)) ;;
        esac
        return 0
    fi

    log_msg "ERROR" "Invalid TTL format: '$raw' (expected Ns, Nm, Nh, 0, or -1)"
    return 1
}

# Resolve effective static parameters for a model and engine.
# Precedence: engine.conf defaults -> model params/fields -> engine overrides -> CLI users
# Args: model_id, engine, [cli_users]
# Output: canonical JSON object on stdout
resolve_model_params() {
    local model_id="$1"
    local engine="${2:-}"
    local cli_users="${3:-}"

    local model_config
    model_config=$(get_model_config "$model_id")
    if [ -z "$model_config" ]; then
        log_msg "ERROR" "Model '$model_id' not found in engine-models.json"
        return "${EXIT_NOT_FOUND:-2}"
    fi

    if [ -n "$cli_users" ] && ! [[ "$cli_users" =~ ^[1-9][0-9]*$ ]]; then
        log_msg "ERROR" "Invalid users value: '$cli_users' (expected positive integer)"
        return "${EXIT_ERROR:-1}"
    fi

    local def_users="${DEFAULT_USERS:-1}"
    local def_ttl="${DEFAULT_TTL:-30m}"
    local def_kv_cache="${DEFAULT_KV_CACHE:-q8_0}"
    local def_flash_attn="${DEFAULT_FLASH_ATTN:-true}"
    local def_thinking="${DEFAULT_THINKING:-off}"
    local def_tools="${DEFAULT_TOOLS:-false}"
    local def_gpu_layers="${DEFAULT_GPU_LAYERS:-99}"

    local resolved
    resolved=$(jq -cn \
        --argjson model "$model_config" \
        --arg engine "$engine" \
        --arg cli_users "$cli_users" \
        --arg def_users "$def_users" \
        --arg def_ttl "$def_ttl" \
        --arg def_kv_cache "$def_kv_cache" \
        --arg def_flash_attn "$def_flash_attn" \
        --arg def_thinking "$def_thinking" \
        --arg def_tools "$def_tools" \
        --arg def_gpu_layers "$def_gpu_layers" \
        '
        def first_defined(arr):
            (arr | map(select(. != null)) | first);
        def first_nonempty(arr):
            (arr | map(select(. != null and . != "")) | first) // "";
        def to_bool:
            if type == "boolean" then .
            elif type == "string" then (ascii_downcase | . == "true" or . == "1" or . == "yes")
            elif type == "number" then (. != 0)
            else false end;

        ($model.engines[$engine] // {}) as $eng |
        ($eng.params // {}) as $ep |
        ($model.params // {}) as $mp |

        (first_defined([$ep.base_ctx, $eng.base_ctx, $mp.base_ctx, $model.base_ctx, 4096]) | tonumber) as $base_ctx |
        ((if $cli_users != "" then $cli_users else first_defined([$ep.users, $mp.users, $def_users]) end) | tonumber) as $users |
        (first_defined([$ep.ttl, $mp.ttl, $def_ttl]) | tostring) as $ttl |
        (first_defined([$ep.thinking, $mp.thinking, $def_thinking]) | tostring | ascii_downcase) as $thinking |
        (first_defined([$ep.tools, $mp.tools, $def_tools]) | to_bool) as $tools |
        (first_defined([$ep.kv_cache, $mp.kv_cache, $def_kv_cache]) | tostring) as $kv_cache |
        (first_defined([$ep.flash_attention, $mp.flash_attention, $def_flash_attn]) | to_bool) as $flash_attention |
        (first_defined([$ep.gpu_layers, $eng.n_gpu_layers, $mp.gpu_layers, $def_gpu_layers]) | tonumber) as $gpu_layers |
        first_nonempty([$eng.mmproj_file, $ep.mmproj_file, $mp.mmproj_file, $model.mmproj_file, $model.common.mmproj_file]) as $mmproj_file |
        ($eng.extra_params // {}) as $extra_params |

        {
            model_id: $model.model_id,
            engine: $engine,
            base_ctx: $base_ctx,
            users: $users,
            max_ctx: ($base_ctx * $users),
            ttl: $ttl,
            thinking: $thinking,
            tools: $tools,
            kv_cache: $kv_cache,
            flash_attention: $flash_attention,
            gpu_layers: $gpu_layers,
            mmproj_file: $mmproj_file,
            extra_params: $extra_params
        }
        ') || {
        log_msg "ERROR" "Failed to resolve parameters for model '$model_id'"
        return "${EXIT_ERROR:-1}"
    }

    local ttl ttl_seconds
    ttl=$(jq -r '.ttl' <<< "$resolved")
    if ! ttl_seconds=$(ttl_to_seconds "$ttl"); then
        return "${EXIT_ERROR:-1}"
    fi

    jq -c --argjson ttl_seconds "$ttl_seconds" '. + {ttl_seconds: $ttl_seconds}' <<< "$resolved"
}

# Returns the prompt template string for a given model family
get_family_template() {
    local family="$1"
    local template_file="$COMMON_DIR/engine-templates.json"
    [ ! -f "$template_file" ] && return 1
    jq -r ".\"$family\".template // empty" "$template_file" 2>/dev/null
}

# Returns newline-separated stop tokens for a given model family
get_family_stops() {
    local family="$1"
    local template_file="$COMMON_DIR/engine-templates.json"
    [ ! -f "$template_file" ] && return 1
    jq -r ".\"$family\".stops[]? // empty" "$template_file" 2>/dev/null
}

# Extract a specific field from model config
get_model_field() {
    local model_id="$1"
    local field="$2"
    
    get_model_config "$model_id" | jq -r ".$field // empty" 2>/dev/null
}

# ============================================================================
# INITIALIZATION
# ============================================================================

# Initialize critical directories
init_directories() {
    local dirs=(
        "$BASE_DIR"
        "$MODELS_ROOT"
        "$LOG_DIR"
    )
    
    for dir in "${dirs[@]}"; do
        if [ -n "$dir" ] && [ ! -d "$dir" ]; then
            mkdir -p "$dir" || {
                log_msg "ERROR" "Failed to create directory: $dir"
                return 1
            }
        fi
    done
    
    return 0
}

log_msg "INFO" "Common utilities loaded"
