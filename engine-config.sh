#!/bin/bash
# ============================================================================
# ENGINE CONFIGURATION BUILDER
# ============================================================================
# Returns system configuration: engines, commands, multi-model support
# 
# USAGE:
#   ./engine-run.sh config
#
# OUTPUT:
#   JSON with engines, commands, multi-model support, models registry
# ============================================================================

set -e

# Determine script directory
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Source common utilities
source "$SCRIPT_DIR/engine-common.sh"

# Load configuration
load_config

# ============================================================================
# BUILD CONFIGURATION JSON
# ============================================================================

build_config() {
    local models_file="$SCRIPT_DIR/engine-models.json"
    
    if [ ! -f "$models_file" ]; then
        json_output "error" "config" "system" "{\"message\":\"engine-models.json not found\"}"
        return $EXIT_NOT_FOUND
    fi
    
    # Get engines list (skip dummy engine for production)
    local engines_array=$(echo "$VALID_ENGINES" | tr ' ' '\n' | grep -v "dummy" | jq -R . | jq -s -c .)
    
    # Get list of engines that support multiple models
    local multi_model_engines=$(echo "$MULTI_MODEL_ENGINES" | tr ' ' '\n' | grep -v "dummy" | jq -R . | jq -s -c .)
    
    # Multi-engine support flag
    local multi_engine_support=$(echo "$MULTI_ENGINE_ENABLED")
    
    # Get model registry
    local models_registry=$(jq -c . "$models_file")
    
    # Command syntax from config
    local commands=$COMMAND_SYNTAX
    
    # Build static defaults object safely with jq
    local defaults_json
    defaults_json=$(jq -cn \
        --arg users "${DEFAULT_USERS:-1}" \
        --arg ttl "${DEFAULT_TTL:-30m}" \
        --arg kv_cache "${DEFAULT_KV_CACHE:-q8_0}" \
        --arg flash_attn "${DEFAULT_FLASH_ATTN:-true}" \
        --arg thinking "${DEFAULT_THINKING:-off}" \
        --arg tools "${DEFAULT_TOOLS:-false}" \
        --arg gpu_layers "${DEFAULT_GPU_LAYERS:-99}" \
        --arg ollama_max_loaded "${OLLAMA_MAX_LOADED_MODELS:-1}" \
        '
        def to_bool: (ascii_downcase | . == "true" or . == "1" or . == "yes");
        {
            users: ($users | tonumber),
            ttl: $ttl,
            kv_cache: $kv_cache,
            flash_attention: ($flash_attn | to_bool),
            thinking: $thinking,
            tools: ($tools | to_bool),
            gpu_layers: ($gpu_layers | tonumber),
            ollama_max_loaded_models: ($ollama_max_loaded | tonumber)
        }')

    # Build complete configuration response
    local config
    config=$(jq -cn \
        --arg os_type "$OS_TYPE" \
        --arg base_dir "$BASE_DIR" \
        --arg models_root "$MODELS_ROOT" \
        --arg log_dir "$LOG_DIR" \
        --argjson defaults "$defaults_json" \
        --argjson engines "$engines_array" \
        --argjson multi_model "$multi_model_engines" \
        --argjson multi_engine "$multi_engine_support" \
        --argjson models "$models_registry" \
        --argjson commands "$commands" \
        '{
            system: {
                os_type: $os_type,
                base_dir: $base_dir,
                models_root: $models_root,
                log_dir: $log_dir
            },
            defaults: $defaults,
            engines: $engines,
            engines_multi_model: $multi_model,
            multi_engine: $multi_engine,
            models: $models,
            commands: $commands
        }')
    
    json_output "success" "config" "system" "$config"
    return $EXIT_SUCCESS
}

# ============================================================================
# MAIN
# ============================================================================

log_msg "INFO" "Building system configuration"

build_config
