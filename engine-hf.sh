#!/bin/bash
# ============================================================================
# ENGINE HF MODULE
# ============================================================================
# Hugging Face model management - single consolidated script
# Usage: ./engine-hf.sh <command> [args...]
# ============================================================================

set -e

# Determine script directory
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Source common utilities
source "$SCRIPT_DIR/engine-common.sh"

# Load configuration
load_config

# ============================================================================
# FUNCTIONS
# ============================================================================

# Show help message (separata funzione)
show_help() {
    cat <<EOF
Engine HF Module v2.0 (curl/wget)
Hugging Face model management for AI Engine (no CLI required)

USAGE:
    engine-hf.sh <command> [args...]

COMMANDS:
    download <model_id> [output_dir] [branch] [options]  Download model from Hugging Face
    files <model_id> [branch] [-f <pattern>...]          List files and sizes in a HF repo
    list [query] [limit] [format]                        List models on Hugging Face
    sync                                                 Scan local models and verify manifest

NOTE:
    To delete local models safely, use: ./engine-storage.sh purge <provider/model>

OPTIONS (global):
    -h, --help               Show this help message

OPTIONS (files & download):
    -f, --filter <pattern>   Only include files matching glob/substring (repeatable)

OPTIONS (download only):
    --all                    Allow downloading all files in multi-GGUF repos without --filter
    --dry-run                Show matching files and total size without downloading

LIST FORMAT (optional, default: table):
    table      Model IDs, one per line (default)
    compact    One-liner per model with separators
    json       Raw JSON output

EXAMPLES:
    engine-hf.sh files SC117/Qwen4-35B-A3B-abliterated-UD-GGUF main -f UD-Q4_K_M -f mmproj
    engine-hf.sh download SC117/Qwen4-35B-A3B-abliterated-UD-GGUF -f UD-Q4_K_M -f mmproj --dry-run
    engine-hf.sh download unsloth/Qwen4-35B-A3B-GGUF ./models main -f "*Q4_K_M*" -f "*mmproj*"
    engine-hf.sh download Qwen/Qwen2.5-7B-Instruct ./custom_models main --all
    engine-hf.sh list "llama" 20
    engine-hf.sh list "llama" 20 table
    engine-hf.sh list "" 100 compact
    engine-hf.sh list "qwen" 50 json
    engine-hf.sh sync

REQUIREMENTS:
    curl                     For API calls and downloads
    jq                       Required for download and formatted list output
    wget (optional)          Preferred for large files (resume capability)

ENVIRONMENT:
    MODELS_ROOT              Base directory for model storage (from config)

EOF
}

# Strip trailing slashes from a string
strip_trailing_slashes() {
    local val="$1"
    while [[ "$val" == */ ]]; do
        val="${val%/}"
    done
    printf '%s' "$val"
}

# Validate and extract a safe local relative path (<provider>/<model> or <model>)
sanitize_model_name() {
    local raw="$1"

    # Reject absolute paths
    if [[ "$raw" == /* ]]; then
        log_msg "ERROR" "Invalid model name (absolute path not allowed): '$raw'"
        return "$EXIT_ERROR"
    fi

    local trimmed
    trimmed="$(strip_trailing_slashes "$raw")"

    if [ -z "$trimmed" ]; then
        log_msg "ERROR" "Invalid model name: '$raw'"
        return "$EXIT_ERROR"
    fi

    # Reject empty segments (e.g. a//b)
    if [[ "$trimmed" == *"//"* ]]; then
        log_msg "ERROR" "Invalid model name (empty path segment): '$raw'"
        return "$EXIT_ERROR"
    fi

    # Split into segments: allow <model> or <provider>/<model>
    local IFS='/'
    local -a parts=()
    read -ra parts <<< "$trimmed"

    if [ "${#parts[@]}" -lt 1 ] || [ "${#parts[@]}" -gt 2 ]; then
        log_msg "ERROR" "Invalid model name (expected '<provider>/<model>' or '<model>'): '$raw'"
        return "$EXIT_ERROR"
    fi

    local seg
    for seg in "${parts[@]}"; do
        if [ -z "$seg" ] || [ "$seg" = "." ] || [ "$seg" = ".." ] || [[ "$seg" == -* ]]; then
            log_msg "ERROR" "Invalid model name segment '$seg' in: '$raw'"
            return "$EXIT_ERROR"
        fi
    done

    printf '%s' "$trimmed"
}

# Format bytes into human-readable string
format_bytes() {
    local bytes="${1:-0}"
    awk -v b="$bytes" 'BEGIN {
        if (b >= 1073741824) printf "%.2f GB", b / 1073741824
        else if (b >= 1048576) printf "%.2f MB", b / 1048576
        else if (b >= 1024) printf "%.2f KB", b / 1024
        else printf "%d B", b
    }'
}

# Check if a file path matches any of the provided glob/substring patterns
matches_any_filter() {
    local file_path="$1"
    shift
    local pat
    for pat in "$@"; do
        # Treat plain strings without glob metacharacters as substring patterns
        if [[ "$pat" != *"*"* ]] && [[ "$pat" != *"?"* ]] && [[ "$pat" != *"["* ]]; then
            pat="*${pat}*"
        fi
        # shellcheck disable=SC2053
        if [[ "$file_path" == $pat ]]; then
            return 0
        fi
    done
    return 1
}

# Get list of files (size<TAB>path) in HF model using recursive tree API
hf_get_file_list() {
    local model_name="$1"
    local branch="${2:-main}"

    local api_url="https://huggingface.co/api/models/$model_name/tree/$branch?recursive=true"
    local response

    if ! response=$(curl -sSf "$api_url" 2>/dev/null); then
        return "$EXIT_ERROR"
    fi

    jq -er 'if type == "array" then .[] | select(.type == "file") | "\(.lfs.size // .size // 0)\t\(.path)" else empty end' <<< "$response" 2>/dev/null
}

# List files and sizes in a Hugging Face repo
hf_files() {
    local raw_model_name=""
    local branch="main"
    local -a filters=()
    local -a positional=()

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                show_help
                return "$EXIT_SUCCESS"
                ;;
            -f|--filter)
                if [ -z "${2:-}" ]; then
                    log_msg "ERROR" "Option $1 requires a non-empty pattern"
                    return "$EXIT_ERROR"
                fi
                filters+=("$2")
                shift 2
                ;;
            -*)
                log_msg "ERROR" "Unknown option for files: $1"
                return "$EXIT_ERROR"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    if [ "${#positional[@]}" -lt 1 ]; then
        log_msg "ERROR" "Model name required for files"
        show_help
        return "$EXIT_ERROR"
    fi
    if [ "${#positional[@]}" -gt 2 ]; then
        log_msg "ERROR" "Too many positional arguments for files (expected: <model_id> [branch])"
        return "$EXIT_ERROR"
    fi

    raw_model_name="${positional[0]}"
    [ "${#positional[@]}" -ge 2 ] && branch="${positional[1]}"

    local model_name
    model_name="$(strip_trailing_slashes "$raw_model_name")"

    if ! sanitize_model_name "$model_name" >/dev/null; then
        return "$EXIT_ERROR"
    fi
    if [[ "$model_name" =~ [[:space:]] ]]; then
        log_msg "ERROR" "Invalid model_id (contains whitespace): '$raw_model_name'"
        return "$EXIT_ERROR"
    fi
    if [ -z "$branch" ] || [[ "$branch" =~ [[:space:]] ]] || [[ "$branch" == *".."* ]]; then
        log_msg "ERROR" "Invalid branch name: '$branch'"
        return "$EXIT_ERROR"
    fi

    if ! command -v curl &> /dev/null; then
        log_msg "ERROR" "curl not found. Install with: sudo apt install curl"
        return "$EXIT_ERROR"
    fi
    if ! command -v jq &> /dev/null; then
        log_msg "ERROR" "jq not found. Install with: sudo apt install jq"
        return "$EXIT_ERROR"
    fi

    local entries
    if ! entries=$(hf_get_file_list "$model_name" "$branch"); then
        log_msg "ERROR" "Failed to fetch file list. Model not found, invalid branch, or API error"
        return "$EXIT_ERROR"
    fi

    local matched=0
    local total_bytes=0
    local size file_path
    while IFS=$'\t' read -r size file_path; do
        [ -z "$file_path" ] && continue
        if [ "${#filters[@]}" -gt 0 ] && ! matches_any_filter "$file_path" "${filters[@]}"; then
            continue
        fi
        matched=$((matched + 1))
        total_bytes=$((total_bytes + size))
        printf '%10s  %s\n' "$(format_bytes "$size")" "$file_path"
    done <<< "$entries"

    if [ "$matched" -eq 0 ]; then
        log_msg "WARN" "No matching files found for '$model_name' (branch: $branch)"
        return "$EXIT_NOT_FOUND"
    fi

    log_msg "INFO" "Total: $matched file(s), $(format_bytes "$total_bytes")"
    return "$EXIT_SUCCESS"
}

# Download a single file from HF using direct URL
hf_download_file() {
    local model_name="$1"
    local file_path="$2"
    local output_dir="$3"
    local branch="${4:-main}"

    # Reject unsafe paths from API response
    if [ -z "$file_path" ] || [[ "$file_path" == /* ]] || \
       [[ "$file_path" == ".." ]] || [[ "$file_path" == ../* ]] || \
       [[ "$file_path" == */../* ]] || [[ "$file_path" == */.. ]]; then
        log_msg "ERROR" "Skipping unsafe file path: '$file_path'"
        return "$EXIT_ERROR"
    fi

    local output_file="$output_dir/$file_path"
    mkdir -p "$(dirname "$output_file")"

    # Construct direct download URL
    local download_url="https://huggingface.co/$model_name/resolve/$branch/$file_path"

    log_msg "INFO" "Downloading $file_path..."

    # Use wget with resume capability (preferred for large files)
    if command -v wget &> /dev/null; then
        if wget -c -q --show-progress \
            -O "$output_file" \
            "$download_url" >&2; then
            log_msg "SUCCESS" "✓ $file_path"
            return "$EXIT_SUCCESS"
        else
            log_msg "ERROR" "Failed to download $file_path"
            return "$EXIT_ERROR"
        fi
    # Fallback to curl
    elif command -v curl &> /dev/null; then
        if curl -fL -C - -o "$output_file" \
            -# "$download_url" >&2; then
            log_msg "SUCCESS" "✓ $file_path"
            return "$EXIT_SUCCESS"
        else
            log_msg "ERROR" "Failed to download $file_path"
            return "$EXIT_ERROR"
        fi
    else
        log_msg "ERROR" "Neither wget nor curl found"
        return "$EXIT_ERROR"
    fi
}

# Download model from Hugging Face
hf_download() {
    local -a filters=()
    local -a positional=()
    local allow_all=false
    local dry_run=false

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                show_help
                return "$EXIT_SUCCESS"
                ;;
            -f|--filter)
                if [ -z "${2:-}" ]; then
                    log_msg "ERROR" "Option $1 requires a non-empty pattern"
                    return "$EXIT_ERROR"
                fi
                filters+=("$2")
                shift 2
                ;;
            --all)
                allow_all=true
                shift
                ;;
            --dry-run)
                dry_run=true
                shift
                ;;
            -*)
                log_msg "ERROR" "Unknown option for download: $1"
                return "$EXIT_ERROR"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    if [ "${#positional[@]}" -lt 1 ]; then
        log_msg "ERROR" "Model name required for download"
        show_help
        return "$EXIT_ERROR"
    fi
    if [ "${#positional[@]}" -gt 3 ]; then
        log_msg "ERROR" "Too many positional arguments for download (expected: <model_id> [output_dir] [branch])"
        return "$EXIT_ERROR"
    fi

    local raw_model_name="${positional[0]}"
    local output_dir="${positional[1]:-$MODELS_ROOT}"
    local branch="${positional[2]:-main}"

    # Validate model_name and extract safe directory name
    local model_name
    model_name="$(strip_trailing_slashes "$raw_model_name")"

    local clean_name
    if ! clean_name="$(sanitize_model_name "$model_name")"; then
        return "$EXIT_ERROR"
    fi

    if [[ "$model_name" =~ [[:space:]] ]]; then
        log_msg "ERROR" "Invalid model_id (contains whitespace): '$raw_model_name'"
        return "$EXIT_ERROR"
    fi

    if [ -z "$output_dir" ]; then
        log_msg "ERROR" "Output directory is empty and MODELS_ROOT is not set"
        return "$EXIT_ERROR"
    fi

    if [ -z "$branch" ] || [[ "$branch" =~ [[:space:]] ]] || [[ "$branch" == *".."* ]]; then
        log_msg "ERROR" "Invalid branch name: '$branch'"
        return "$EXIT_ERROR"
    fi

    # Check required tools before creating directories
    if ! command -v curl &> /dev/null; then
        log_msg "ERROR" "curl not found. Install with: sudo apt install curl"
        return "$EXIT_ERROR"
    fi

    if ! command -v jq &> /dev/null; then
        log_msg "ERROR" "jq not found. Install with: sudo apt install jq"
        return "$EXIT_ERROR"
    fi

    # Get file list from HF API
    log_msg "INFO" "Fetching file list from Hugging Face ($model_name, branch: $branch)..."
    local entries
    if ! entries=$(hf_get_file_list "$model_name" "$branch"); then
        log_msg "ERROR" "Failed to fetch file list. Model not found, invalid branch, or API error"
        return "$EXIT_ERROR"
    fi

    if [ -z "$entries" ]; then
        log_msg "ERROR" "No files found for model '$model_name' on branch '$branch'"
        return "$EXIT_ERROR"
    fi

    # Filter files and compute totals
    local -a selected_files=()
    local total_bytes=0
    local gguf_count=0
    local size file_path

    while IFS=$'\t' read -r size file_path; do
        [ -z "$file_path" ] && continue
        if [ "${#filters[@]}" -gt 0 ] && ! matches_any_filter "$file_path" "${filters[@]}"; then
            continue
        fi
        selected_files+=("$file_path")
        total_bytes=$((total_bytes + size))
        if [[ "${file_path,,}" == *.gguf ]]; then
            gguf_count=$((gguf_count + 1))
        fi
    done <<< "$entries"

    if [ "${#selected_files[@]}" -eq 0 ]; then
        log_msg "ERROR" "No files matched the specified filter(s) in '$model_name'"
        return "$EXIT_NOT_FOUND"
    fi

    # Safety guard: prevent accidentally downloading all quantizations from multi-GGUF repos
    if [ "${#filters[@]}" -eq 0 ] && [ "$allow_all" = false ] && [ "$gguf_count" -gt 1 ]; then
        log_msg "ERROR" "Refusing unfiltered download: $gguf_count GGUF files found (${#selected_files[@]} total files, $(format_bytes "$total_bytes"))."
        log_msg "INFO" "Inspect files with: engine-hf.sh files $model_name $branch"
        log_msg "INFO" "Or filter with:     engine-hf.sh download $model_name --filter <pattern> (e.g. Q4_K_M)"
        log_msg "INFO" "Or pass --all to download every file."
        return "$EXIT_ERROR"
    fi

    if [ "$dry_run" = true ]; then
        log_msg "INFO" "Dry-run: ${#selected_files[@]} file(s) would be downloaded ($(format_bytes "$total_bytes")) to $output_dir/$clean_name:"
        for file_path in "${selected_files[@]}"; do
            printf '%s\n' "$file_path"
        done
        return "$EXIT_SUCCESS"
    fi

    # Create output directories only after validation and filtering succeed
    mkdir -p "$output_dir"
    local model_path="$output_dir/$clean_name"
    mkdir -p "$model_path"

    log_msg "INFO" "Downloading ${#selected_files[@]} file(s) ($(format_bytes "$total_bytes")) to $model_path..."

    # Download each selected file
    local file_count=0
    local success_count=0

    for file_path in "${selected_files[@]}"; do
        file_count=$((file_count + 1))

        if hf_download_file "$model_name" "$file_path" "$model_path" "$branch"; then
            success_count=$((success_count + 1))
        fi
    done

    log_msg "SUCCESS" "Model downloaded: $success_count/$file_count files"

    if [ "$success_count" -eq "$file_count" ]; then
        return "$EXIT_SUCCESS"
    else
        return "$EXIT_ERROR"
    fi
}

# List models on Hugging Face
hf_list() {
    local query="${1:-}"
    local limit="${2:-50}"
    local format="${3:-table}"  # table, compact, json

    # Validate limit (positive integer)
    if ! [[ "$limit" =~ ^[1-9][0-9]*$ ]]; then
        log_msg "ERROR" "Invalid limit: '$limit' (expected a positive integer)"
        return "$EXIT_ERROR"
    fi

    # Validate format
    case "$format" in
        table|compact|json) ;;
        *)
            log_msg "ERROR" "Invalid format: '$format' (expected: table, compact, or json)"
            return "$EXIT_ERROR"
            ;;
    esac

    log_msg "INFO" "Fetching models from Hugging Face..."

    # Check if curl is available
    if ! command -v curl &> /dev/null; then
        log_msg "ERROR" "curl not found. Install with: sudo apt install curl"
        return "$EXIT_ERROR"
    fi

    # Check if jq is available for JSON parsing
    local plain_json=false
    if ! command -v jq &> /dev/null; then
        log_msg "WARN" "jq not found. Output will be raw JSON. Install with: sudo apt install jq"
        plain_json=true
    fi

    # Build curl arguments with proper URL encoding
    local curl_args=(-sSfG "https://huggingface.co/api/models" --data-urlencode "limit=$limit")
    if [ -n "$query" ]; then
        curl_args+=(--data-urlencode "search=$query")
    fi

    # Fetch models from HF API
    local response
    if ! response=$(curl "${curl_args[@]}" 2>/dev/null); then
        log_msg "ERROR" "Failed to fetch models from Hugging Face API"
        return "$EXIT_ERROR"
    fi

    if [ -z "$response" ]; then
        log_msg "ERROR" "Empty response from Hugging Face API"
        return "$EXIT_ERROR"
    fi

    # Parse and format output
    if [ "$plain_json" = true ] || [ "$format" = "json" ]; then
        printf '%s\n' "$response"
    elif [ "$format" = "compact" ]; then
        if ! jq -er '.[] | "\(.id) | ⭐ \(.likes // 0) | ↓ \(.downloads // 0)"' <<< "$response" 2>/dev/null; then
            log_msg "ERROR" "Failed to parse Hugging Face API response"
            return "$EXIT_ERROR"
        fi
    else
        # Table format (default) - just model IDs, clean and simple
        if ! jq -er '.[] | .id' <<< "$response" 2>/dev/null; then
            log_msg "ERROR" "Failed to parse Hugging Face API response"
            return "$EXIT_ERROR"
        fi
    fi

    return "$EXIT_SUCCESS"
}

# Delete model from local storage
hf_delete() {
    local model_name="$1"

    if [ -z "$MODELS_ROOT" ]; then
        log_msg "ERROR" "MODELS_ROOT is not configured"
        return "$EXIT_ERROR"
    fi

    local clean_name
    if ! clean_name="$(sanitize_model_name "$model_name")"; then
        return "$EXIT_ERROR"
    fi

    local normalized_root
    normalized_root="$(strip_trailing_slashes "$MODELS_ROOT")"
    local model_path="$normalized_root/$clean_name"

    if [ -z "$normalized_root" ] || [ "$model_path" = "/" ] || [ "$model_path" = "$normalized_root" ]; then
        log_msg "ERROR" "Refusing to delete unsafe path: '$model_path'"
        return "$EXIT_ERROR"
    fi

    if [ ! -d "$model_path" ]; then
        # If only <model> was given, check whether it exists under a provider subdir
        if [[ "$clean_name" != *"/"* ]]; then
            local -a matches=()
            local candidate
            for candidate in "$normalized_root"/*/"$clean_name"; do
                [ -d "$candidate" ] && matches+=("${candidate#"$normalized_root"/}")
            done
            if [ "${#matches[@]}" -gt 0 ]; then
                log_msg "WARN" "Model not found at: $model_path"
                log_msg "INFO" "Found under provider(s): ${matches[*]}"
                log_msg "INFO" "Re-run with explicit provider: engine-hf.sh delete ${matches[0]}"
                return "$EXIT_NOT_FOUND"
            fi
        fi
        log_msg "WARN" "Model not found: $model_path"
        return "$EXIT_NOT_FOUND"
    fi

    log_msg "WARN" "Deleting model: $model_path"
    rm -rf -- "$model_path"

    # Remove parent provider directory if it is now empty
    if [[ "$clean_name" == *"/"* ]]; then
        local provider_dir="$normalized_root/${clean_name%%/*}"
        rmdir -- "$provider_dir" 2>/dev/null || true
    fi

    log_msg "SUCCESS" "Model deleted successfully"
    return "$EXIT_SUCCESS"
}

# Sync model manifest
hf_sync() {
    local manifest_file="$SCRIPT_DIR/engine-models.json"

    if [ ! -f "$manifest_file" ]; then
        log_msg "ERROR" "Manifest file not found: $manifest_file"
        return "$EXIT_NOT_FOUND"
    fi

    if [ -z "$MODELS_ROOT" ] || [ ! -d "$MODELS_ROOT" ]; then
        log_msg "ERROR" "MODELS_ROOT directory not found: '${MODELS_ROOT:-<unset>}'"
        return "$EXIT_NOT_FOUND"
    fi

    log_msg "INFO" "Syncing model manifest..."

    # Detect both <provider>/<model> and legacy flat <model> directories
    local -a found_models=()
    local normalized_root
    normalized_root="$(strip_trailing_slashes "$MODELS_ROOT")"
    local top_dir sub_dir top_name sub_name has_files has_subdirs

    for top_dir in "$normalized_root"/*; do
        [ -d "$top_dir" ] || continue
        top_name="$(basename "$top_dir")"
        has_files=$(find "$top_dir" -maxdepth 1 -type f -print -quit 2>/dev/null || true)
        has_subdirs=$(find "$top_dir" -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null || true)

        if [ -n "$has_files" ] || [ -z "$has_subdirs" ]; then
            found_models+=("$top_name")
        else
            for sub_dir in "$top_dir"/*; do
                [ -d "$sub_dir" ] || continue
                sub_name="$(basename "$sub_dir")"
                found_models+=("$top_name/$sub_name")
            done
        fi
    done

    if [ "${#found_models[@]}" -eq 0 ]; then
        log_msg "WARN" "No models found in $MODELS_ROOT"
        return "$EXIT_ERROR"
    fi

    local model
    for model in "${found_models[@]}"; do
        log_msg "INFO" "Found model: $model"
    done

    return "$EXIT_SUCCESS"
}

# ============================================================================
# MAIN
# ============================================================================

echo "=== Engine HF Module v2.0 (curl/wget) ===" >&2

# Parse arguments
if [ $# -lt 1 ]; then
    show_help
    exit "$EXIT_ERROR"
fi

COMMAND="$1"
shift

echo "→ HF Command: $COMMAND" >&2

# Execute command
case "$COMMAND" in
    "download")
        hf_download "$@"
        exit $?
        ;;
    "files")
        hf_files "$@"
        exit $?
        ;;
    "list")
        if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
            show_help
            exit "$EXIT_SUCCESS"
        fi
        hf_list "$@"
        exit $?
        ;;
    "delete")
        local_target="${1:-<provider/model>}"
        log_msg "WARN" "Local deletion has been moved to engine-storage.sh for safety."
        log_msg "INFO" "Preview: ./engine-storage.sh purge $local_target --dry-run"
        log_msg "INFO" "Delete:  ./engine-storage.sh purge $local_target"
        exit "$EXIT_ERROR"
        ;;
    "sync")
        if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
            show_help
            exit "$EXIT_SUCCESS"
        fi
        hf_sync "$@"
        exit $?
        ;;
    "help"|"-h"|"--help")
        show_help
        exit "$EXIT_SUCCESS"
        ;;
    *)
        log_msg "ERROR" "Unknown command: $COMMAND"
        show_help
        exit "$EXIT_ERROR"
        ;;
esac
