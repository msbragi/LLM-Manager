#!/bin/bash
# ============================================================================
# ENGINE STORAGE MODULE
# ============================================================================
# Disk space inspection and safe cleanup for MODELS_ROOT
# Usage: ./engine-storage.sh <command> [args...]
# ============================================================================

set -e

# Determine script directory
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Source common utilities
source "$SCRIPT_DIR/engine-common.sh"

# Load configuration
load_config

# ============================================================================
# HELPERS
# ============================================================================

show_help() {
    cat <<EOF
Engine Storage Module v1.1
Disk space management and safe cleanup for AI Engine models

USAGE:
    engine-storage.sh <command> [args...]

COMMANDS:
    scan [options]                       Scan MODELS_ROOT (table view or JSON)
    status [options]                     Alias for scan
    clean-empty [--dry-run]              Remove empty non-managed directories in MODELS_ROOT
    purge <target> [options]             Safely delete a single pure GGUF model/file

OPTIONS (global):
    -h, --help               Show this help message

OPTIONS (scan / status):
    --json                   Emit machine-readable JSON instead of the formatted table
    --sort <col>             Sort tables by column: size (default, desc), provider,
                             model, in-use, or manifest
    --orphans                Show only orphan GGUF models (not referenced in manifest)

OPTIONS (clean-empty):
    --dry-run                Show empty directories that would be removed without deleting

OPTIONS (purge):
    --dry-run                Show what would be deleted without removing anything
    -y, --yes                Skip interactive confirmation prompt
    --force                  Allow purging even if referenced in engine-models.json
                             (NEVER bypasses managed repo or provider-dir protection)

SAFETY:
    - Direct deletion inside Ollama (blobs, manifests*) or Strata (Strata/models)
      is always refused; use native engine commands instead.
    - Deleting an entire provider directory (e.g. 'bartowski', 'SC117') is refused;
      purge one model at a time.
    - Path traversal, absolute paths, symlinks escaping MODELS_ROOT, and deleting
      MODELS_ROOT itself are blocked.

EXAMPLES:
    engine-storage.sh scan
    engine-storage.sh scan --orphans
    engine-storage.sh scan --sort provider
    engine-storage.sh scan --sort model
    engine-storage.sh scan --sort in-use
    engine-storage.sh scan --sort manifest
    engine-storage.sh scan --json
    engine-storage.sh clean-empty --dry-run
    engine-storage.sh clean-empty
    engine-storage.sh purge SC117/Qwen4-35B-A3B-abliterated-UD-GGUF --dry-run
    engine-storage.sh purge SC117/Qwen4-35B-A3B-abliterated-UD-GGUF

ENVIRONMENT:
    MODELS_ROOT              Base directory for model storage (from engine.conf)

EOF
}

strip_trailing_slashes() {
    local val="$1"
    while [[ "$val" == */ ]]; do
        val="${val%/}"
    done
    printf '%s' "$val"
}

require_models_root() {
    if [ -z "${MODELS_ROOT:-}" ]; then
        log_msg "ERROR" "MODELS_ROOT is not configured in engine.conf"
        return "$EXIT_ERROR"
    fi
    local normalized
    normalized="$(strip_trailing_slashes "$MODELS_ROOT")"
    if [ -z "$normalized" ] || [ "$normalized" = "/" ]; then
        log_msg "ERROR" "MODELS_ROOT points to an unsafe path: '$MODELS_ROOT'"
        return "$EXIT_ERROR"
    fi
    if [ ! -d "$normalized" ]; then
        log_msg "ERROR" "MODELS_ROOT directory not found: '$normalized'"
        return "$EXIT_NOT_FOUND"
    fi
    MODELS_ROOT_NORM="$normalized"
    return "$EXIT_SUCCESS"
}

format_bytes() {
    local bytes="${1:-0}"
    awk -v b="$bytes" 'BEGIN {
        if (b >= 1099511627776) printf "%.2f TB", b / 1099511627776
        else if (b >= 1073741824) printf "%.2f GB", b / 1073741824
        else if (b >= 1048576) printf "%.2f MB", b / 1048576
        else if (b >= 1024) printf "%.2f KB", b / 1024
        else printf "%d B", b
    }'
}

get_size_bytes() {
    local target="$1"
    local size
    size=$(du -sb -- "$target" 2>/dev/null | awk '{print $1}') || size=0
    printf '%s' "${size:-0}"
}

# Get disk space info for MODELS_ROOT partition: "total_bytes|avail_bytes|used_pct"
get_disk_info() {
    local path="$1"
    local line
    line=$(df -PB1 -- "$path" 2>/dev/null | awk 'NR==2 {print $2 "|" $4 "|" $5}') || line=""
    printf '%s' "$line"
}

# Check if a relative path under MODELS_ROOT belongs to a managed repository
# Case-insensitive to protect NTFS/WSL mounts as well
is_managed_relpath() {
    local rel="$1"
    local top="${rel%%/*}"
    local lower="${top,,}"
    case "$lower" in
        blobs|manifests|manifests*|strata)
            return 0
            ;;
    esac
    return 1
}

managed_repo_type() {
    local rel="$1"
    local top="${rel%%/*}"
    local lower="${top,,}"
    case "$lower" in
        blobs|manifests|manifests*)
            printf 'ollama'
            ;;
        strata)
            printf 'strata'
            ;;
        *)
            printf ''
            ;;
    esac
}

# Validate a user-supplied relative target path for purge
sanitize_purge_target() {
    local raw="$1"

    if [ -z "$raw" ]; then
        log_msg "ERROR" "Target path cannot be empty"
        return "$EXIT_ERROR"
    fi
    if [[ "$raw" == /* ]]; then
        log_msg "ERROR" "Absolute paths are not allowed: '$raw'"
        return "$EXIT_ERROR"
    fi

    local trimmed
    trimmed="$(strip_trailing_slashes "$raw")"
    if [ -z "$trimmed" ]; then
        log_msg "ERROR" "Invalid target path: '$raw'"
        return "$EXIT_ERROR"
    fi
    if [[ "$trimmed" == *"//"* ]]; then
        log_msg "ERROR" "Invalid target path (empty segment): '$raw'"
        return "$EXIT_ERROR"
    fi

    local IFS='/'
    local -a parts=()
    read -ra parts <<< "$trimmed"

    local seg
    for seg in "${parts[@]}"; do
        if [ -z "$seg" ] || [ "$seg" = "." ] || [ "$seg" = ".." ] || [[ "$seg" == -* ]]; then
            log_msg "ERROR" "Invalid path segment '$seg' in target: '$raw'"
            return "$EXIT_ERROR"
        fi
    done

    printf '%s' "$trimmed"
}

# Extract shard prefix if filename matches *-00001-of-00002.gguf
shard_prefix() {
    local fname="$1"
    if [[ "$fname" =~ ^(.+)-[0-9]{5}-of-[0-9]{5}\.gguf$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
}

# Load manifest references into global associative arrays:
#   MANIFEST_FILES[filename]     = "model_id1,model_id2"
#   MANIFEST_SHARDS[prefix]      = "model_id1,..."
#   MANIFEST_OLLAMA[ollama_name] = "file_name"
#   MANIFEST_OLLAMA_ID[tag_or_name] = "model_id"
#   MANIFEST_STRATA_ID[strata_key]  = "model_id"
#   MANIFEST_EXPECTED_FILES[model_id] = "file_name"
declare -A MANIFEST_FILES=()
declare -A MANIFEST_SHARDS=()
declare -A MANIFEST_OLLAMA=()
declare -A MANIFEST_OLLAMA_ID=()
declare -A MANIFEST_STRATA_ID=()
declare -A MANIFEST_EXPECTED_FILES=()

load_manifest_refs() {
    local manifest_file="$SCRIPT_DIR/engine-models.json"
    [ ! -f "$manifest_file" ] && return 0
    command -v jq &>/dev/null || return 0

    local mid fname mproj oname ntag smid sfamily pfx
    while IFS='|' read -r mid fname mproj oname ntag smid sfamily; do
        [ -z "$mid" ] && continue

        if [ -n "$fname" ] && [ "$fname" != "null" ]; then
            MANIFEST_EXPECTED_FILES["$mid"]="$fname"
            if [ -n "${MANIFEST_FILES[$fname]:-}" ]; then
                MANIFEST_FILES["$fname"]="${MANIFEST_FILES[$fname]},$mid"
            else
                MANIFEST_FILES["$fname"]="$mid"
            fi
            pfx="$(shard_prefix "$fname")"
            if [ -n "$pfx" ]; then
                if [ -n "${MANIFEST_SHARDS[$pfx]:-}" ]; then
                    MANIFEST_SHARDS["$pfx"]="${MANIFEST_SHARDS[$pfx]},$mid"
                else
                    MANIFEST_SHARDS["$pfx"]="$mid"
                fi
            fi
            if [ -n "$oname" ] && [ "$oname" != "null" ]; then
                MANIFEST_OLLAMA["$oname"]="$fname"
            fi
        fi

        if [ -n "$mproj" ] && [ "$mproj" != "null" ]; then
            if [ -n "${MANIFEST_FILES[$mproj]:-}" ]; then
                MANIFEST_FILES["$mproj"]="${MANIFEST_FILES[$mproj]},$mid"
            else
                MANIFEST_FILES["$mproj"]="$mid"
            fi
        fi

        if [ -n "$oname" ] && [ "$oname" != "null" ]; then
            MANIFEST_OLLAMA_ID["$oname"]="$mid"
            MANIFEST_OLLAMA_ID["${oname}:latest"]="$mid"
        fi
        if [ -n "$ntag" ] && [ "$ntag" != "null" ]; then
            MANIFEST_OLLAMA_ID["$ntag"]="$mid"
        fi

        if [ -n "$smid" ] && [ "$smid" != "null" ]; then
            if [ -n "${MANIFEST_STRATA_ID[$smid]:-}" ]; then
                MANIFEST_STRATA_ID["$smid"]="${MANIFEST_STRATA_ID[$smid]},$mid"
            else
                MANIFEST_STRATA_ID["$smid"]="$mid"
            fi
        fi
        if [ -n "$sfamily" ] && [ "$sfamily" != "null" ]; then
            if [ -n "${MANIFEST_STRATA_ID[$sfamily]:-}" ]; then
                MANIFEST_STRATA_ID["$sfamily"]="${MANIFEST_STRATA_ID[$sfamily]},$mid"
            else
                MANIFEST_STRATA_ID["$sfamily"]="$mid"
            fi
        fi
    done < <(jq -r '.[] | [
        (.model_id // ""),
        (.file_name // ""),
        (.mmproj_file // .params.mmproj_file // .common.mmproj_file // .engines.llama.mmproj_file // .engines.llama.params.mmproj_file // .engines.ollama.mmproj_file // ""),
        (.engines.ollama.ollama_name // ""),
        (.engines.ollama.native_tag // ""),
        (.engines.strata.strata_model_id // ""),
        (.engines.strata.family // "")
    ] | join("|")' "$manifest_file" 2>/dev/null || true)
}

# Detect currently active/loaded models and Ollama tags (best-effort, 1s timeout)
declare -A ACTIVE_FILES=()
declare -A ACTIVE_OLLAMA_MODELS=()
declare -A ACTIVE_STRATA_MODELS=()
OLLAMA_ONLINE=false
OLLAMA_ACTIVE=false
LLAMA_ACTIVE=false
STRATA_ACTIVE=false
# Ollama tag rows: "name|size_bytes"
OLLAMA_TAG_ROWS=()

detect_active_models() {
    command -v curl &>/dev/null || return 0
    command -v jq &>/dev/null || return 0

    local host
    host="$(get_api_host 2>/dev/null || echo "localhost")"

    # Check llama-server
    local llama_port="${LLAMA_PORT:-8080}"
    local llama_resp
    if llama_resp=$(curl -sSf --max-time 1 "http://${host}:${llama_port}/v1/models" 2>/dev/null); then
        LLAMA_ACTIVE=true
        local mpath mbase
        while IFS= read -r mpath; do
            [ -z "$mpath" ] && continue
            mbase="$(basename "$mpath")"
            ACTIVE_FILES["$mbase"]="llama"
        done < <(jq -r '.data[]?.id // empty, .models[]?.name // empty' <<< "$llama_resp" 2>/dev/null || true)
    fi

    # Check Ollama (/api/ps + /api/tags)
    local ollama_port="${OLLAMA_PORT:-11434}"
    local ollama_resp
    if ollama_resp=$(curl -sSf --max-time 1 "http://${host}:${ollama_port}/api/ps" 2>/dev/null); then
        OLLAMA_ONLINE=true
        local running_names
        running_names=$(jq -r '.models[]?.name // empty' <<< "$ollama_resp" 2>/dev/null || true)
        if [ -n "$running_names" ]; then
            OLLAMA_ACTIVE=true
            local rname base_rname mapped_file
            while IFS= read -r rname; do
                [ -z "$rname" ] && continue
                ACTIVE_OLLAMA_MODELS["$rname"]=1
                base_rname="${rname%%:*}"
                ACTIVE_OLLAMA_MODELS["$base_rname"]=1
                mapped_file="${MANIFEST_OLLAMA[$rname]:-${MANIFEST_OLLAMA[$base_rname]:-}}"
                if [ -n "$mapped_file" ]; then
                    ACTIVE_FILES["$mapped_file"]="ollama"
                fi
            done <<< "$running_names"
        fi
    fi

    local tags_resp
    if tags_resp=$(curl -sSf --max-time 1 "http://${host}:${ollama_port}/api/tags" 2>/dev/null); then
        OLLAMA_ONLINE=true
        local tname tsize
        while IFS=$'\t' read -r tname tsize; do
            [ -z "$tname" ] && continue
            OLLAMA_TAG_ROWS+=("${tname}|${tsize:-0}")
        done < <(jq -r '.models[]? | [(.name // ""), (.size // 0)] | @tsv' <<< "$tags_resp" 2>/dev/null || true)
    fi

    # Check Strata
    local strata_port="${STRATA_PORT:-8090}"
    local strata_resp
    if strata_resp=$(curl -sSf --max-time 1 "http://${host}:${strata_port}/v1/models" 2>/dev/null); then
        STRATA_ACTIVE=true
        local sid
        while IFS= read -r sid; do
            [ -z "$sid" ] && continue
            ACTIVE_STRATA_MODELS["$sid"]=1
        done < <(jq -r '.data[]?.id // empty' <<< "$strata_resp" 2>/dev/null || true)
    elif curl -sSf --max-time 1 "http://${host}:${strata_port}/health" >/dev/null 2>&1; then
        STRATA_ACTIVE=true
    fi
}

# Check all files inside a path against MANIFEST_FILES / MANIFEST_SHARDS
# Sets MATCHED_MANIFEST_IDS and MATCHED_ACTIVE_ENGINES
# Also records every seen basename into SEEN_DISK_FILES if RECORD_SEEN_FILES=true
declare -A SEEN_DISK_FILES=()
RECORD_SEEN_FILES=false

inspect_path_refs() {
    local target_path="$1"
    MATCHED_MANIFEST_IDS=""
    MATCHED_ACTIVE_ENGINES=""

    local -A seen_ids=()
    local -A seen_eng=()
    local f fname pfx ids eng

    local -a files_to_check=()
    if [ -f "$target_path" ]; then
        files_to_check=("$target_path")
    elif [ -d "$target_path" ]; then
        while IFS= read -r -d '' f; do
            files_to_check+=("$f")
        done < <(find "$target_path" -type f -print0 2>/dev/null || true)
    fi

    for f in "${files_to_check[@]}"; do
        fname="$(basename "$f")"
        [ "$RECORD_SEEN_FILES" = true ] && SEEN_DISK_FILES["$fname"]=1

        ids="${MANIFEST_FILES[$fname]:-}"
        if [ -z "$ids" ]; then
            pfx="$(shard_prefix "$fname")"
            [ -n "$pfx" ] && ids="${MANIFEST_SHARDS[$pfx]:-}"
        fi
        if [ -n "$ids" ]; then
            local IFS=','
            local id
            for id in $ids; do
                seen_ids["$id"]=1
            done
        fi

        eng="${ACTIVE_FILES[$fname]:-}"
        if [ -n "$eng" ]; then
            seen_eng["$eng"]=1
        fi
    done

    if [ "${#seen_ids[@]}" -gt 0 ]; then
        MATCHED_MANIFEST_IDS=$(printf '%s\n' "${!seen_ids[@]}" | sort | paste -sd ',' -)
    fi
    if [ "${#seen_eng[@]}" -gt 0 ]; then
        MATCHED_ACTIVE_ENGINES=$(printf '%s\n' "${!seen_eng[@]}" | sort | paste -sd ',' -)
    fi
}

# Find non-managed empty directories inside MODELS_ROOT (excluding MODELS_ROOT itself)
find_empty_non_managed_dirs() {
    local root="$1"
    local dir rel
    while IFS= read -r -d '' dir; do
        rel="${dir#"$root"/}"
        [ -z "$rel" ] && continue
        if is_managed_relpath "$rel"; then
            continue
        fi
        printf '%s\n' "$rel"
    done < <(find "$root" -mindepth 1 -type d -empty -print0 2>/dev/null || true)
}

# Truncate string cleanly for fixed-width table columns
trunc_str() {
    local s="$1"
    local max="$2"
    if [ "${#s}" -gt "$max" ]; then
        printf '%s…' "${s:0:$((max - 1))}"
    else
        printf '%s' "$s"
    fi
}

# ============================================================================
# COMMANDS
# ============================================================================

cmd_scan() {
    local output_json=false
    local sort_by="size"
    local only_orphans=false

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                show_help
                return "$EXIT_SUCCESS"
                ;;
            --json)
                output_json=true
                shift
                ;;
            --orphans)
                only_orphans=true
                shift
                ;;
            --sort)
                if [ -z "${2:-}" ]; then
                    log_msg "ERROR" "Option --sort requires a column: size, provider, model, in-use, or manifest"
                    return "$EXIT_ERROR"
                fi
                case "${2,,}" in
                    size)                sort_by="size" ;;
                    provider|name)       sort_by="provider" ;;
                    model)               sort_by="model" ;;
                    in-use|in_use|use)   sort_by="in-use" ;;
                    manifest)            sort_by="manifest" ;;
                    *)
                        log_msg "ERROR" "Invalid --sort value: '$2' (expected: size, provider, model, in-use, or manifest)"
                        return "$EXIT_ERROR"
                        ;;
                esac
                shift 2
                ;;
            *)
                log_msg "ERROR" "Unknown option for scan: $1"
                return "$EXIT_ERROR"
                ;;
        esac
    done

    require_models_root || return $?
    load_manifest_refs
    detect_active_models

    # Disk space info
    local disk_info disk_total_bytes=0 disk_avail_bytes=0 disk_used_pct=""
    disk_info="$(get_disk_info "$MODELS_ROOT_NORM")"
    if [ -n "$disk_info" ]; then
        IFS='|' read -r disk_total_bytes disk_avail_bytes disk_used_pct <<< "$disk_info"
    fi

    # Collect GGUF / downloaded entries: "provider|model|bytes|in_use|manifest|relpath|is_orphan"
    local -a gguf_rows=()
    local gguf_total_bytes=0
    local orphan_count=0

    # Collect Managed repo entries: "engine|model_or_repo|bytes|in_use|manifest_or_hint"
    local -a managed_rows=()
    local managed_total_bytes=0
    local ollama_disk_bytes=0
    local ollama_parts=()
    local strata_disk_bytes=0
    local strata_dir=""

    RECORD_SEEN_FILES=true
    SEEN_DISK_FILES=()

    local entry name lower sub sub_name has_files has_subdirs bytes in_use_label manifest_label is_orphan

    shopt -s nullglob
    for entry in "$MODELS_ROOT_NORM"/*; do
        name="$(basename "$entry")"
        lower="${name,,}"

        # Managed repositories
        case "$lower" in
            blobs|manifests|manifests*)
                bytes="$(get_size_bytes "$entry")"
                ollama_disk_bytes=$((ollama_disk_bytes + bytes))
                ollama_parts+=("$name")
                continue
                ;;
            strata)
                strata_dir="$entry"
                if [ -d "$entry/models" ]; then
                    bytes="$(get_size_bytes "$entry/models")"
                else
                    bytes="$(get_size_bytes "$entry")"
                fi
                strata_disk_bytes=$((strata_disk_bytes + bytes))
                continue
                ;;
        esac

        # Ignore loose files directly in MODELS_ROOT (e.g. config/backup files)
        [ -d "$entry" ] || continue

        # Distinguish <provider>/<model> vs legacy flat <model>
        has_files=$(find "$entry" -maxdepth 1 -type f -print -quit 2>/dev/null || true)
        has_subdirs=$(find "$entry" -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null || true)

        if [ -n "$has_files" ] || [ -z "$has_subdirs" ]; then
            if [ -z "$has_files" ] && [ -z "$has_subdirs" ]; then
                continue
            fi
            bytes="$(get_size_bytes "$entry")"
            gguf_total_bytes=$((gguf_total_bytes + bytes))
            inspect_path_refs "$entry"
            in_use_label="no"
            [ -n "$MATCHED_ACTIVE_ENGINES" ] && in_use_label="yes ($MATCHED_ACTIVE_ENGINES)"
            if [ -n "$MATCHED_MANIFEST_IDS" ]; then
                manifest_label="yes ($MATCHED_MANIFEST_IDS)"
                is_orphan="false"
            else
                manifest_label="no (orphan)"
                is_orphan="true"
                orphan_count=$((orphan_count + 1))
            fi
            gguf_rows+=("-|$name|$bytes|$in_use_label|$manifest_label|$name|$is_orphan")
        else
            for sub in "$entry"/*; do
                [ -d "$sub" ] || continue
                sub_name="$(basename "$sub")"
                if [ -z "$(find "$sub" -mindepth 1 -print -quit 2>/dev/null || true)" ]; then
                    continue
                fi
                bytes="$(get_size_bytes "$sub")"
                gguf_total_bytes=$((gguf_total_bytes + bytes))
                inspect_path_refs "$sub"
                in_use_label="no"
                [ -n "$MATCHED_ACTIVE_ENGINES" ] && in_use_label="yes ($MATCHED_ACTIVE_ENGINES)"
                if [ -n "$MATCHED_MANIFEST_IDS" ]; then
                    manifest_label="yes ($MATCHED_MANIFEST_IDS)"
                    is_orphan="false"
                else
                    manifest_label="no (orphan)"
                    is_orphan="true"
                    orphan_count=$((orphan_count + 1))
                fi
                gguf_rows+=("$name|$sub_name|$bytes|$in_use_label|$manifest_label|$name/$sub_name|$is_orphan")
            done
        fi
    done

    # Build detailed managed repository rows (Ollama & Strata)
    if [ "${#ollama_parts[@]}" -gt 0 ]; then
        managed_total_bytes=$((managed_total_bytes + ollama_disk_bytes))
        if [ "$OLLAMA_ONLINE" = true ] && [ "${#OLLAMA_TAG_ROWS[@]}" -gt 0 ]; then
            local trow tname tsize base_tname t_use t_man mid
            for trow in "${OLLAMA_TAG_ROWS[@]}"; do
                IFS='|' read -r tname tsize <<< "$trow"
                base_tname="${tname%%:*}"
                t_use="no"
                if [ -n "${ACTIVE_OLLAMA_MODELS[$tname]:-}" ] || [ -n "${ACTIVE_OLLAMA_MODELS[$base_tname]:-}" ]; then
                    t_use="yes"
                fi
                mid="${MANIFEST_OLLAMA_ID[$tname]:-${MANIFEST_OLLAMA_ID[$base_tname]:-}}"
                if [ -n "$mid" ]; then
                    t_man="yes ($mid)"
                else
                    t_man="no (ollama rm)"
                fi
                managed_rows+=("ollama|$tname|$tsize|$t_use|$t_man")
            done
        else
            local ollama_label
            ollama_label=$(printf '%s\n' "${ollama_parts[@]}" | paste -sd '+' -)
            local ollama_use="offline"
            [ "$OLLAMA_ACTIVE" = true ] && ollama_use="active"
            managed_rows+=("ollama|$ollama_label|$ollama_disk_bytes|$ollama_use|managed (ollama rm)")
        fi
    fi

    if [ -n "$strata_dir" ]; then
        managed_total_bytes=$((managed_total_bytes + strata_disk_bytes))
        local strata_models_dir="$strata_dir/models"
        local strata_listed=0
        if [ -d "$strata_models_dir" ]; then
            local sentry sname sbytes s_use s_man smid
            for sentry in "$strata_models_dir"/*; do
                [ -e "$sentry" ] || continue
                sname="$(basename "$sentry")"
                sbytes="$(get_size_bytes "$sentry")"
                s_use="no"
                if [ -n "${ACTIVE_STRATA_MODELS[$sname]:-}" ]; then
                    s_use="yes"
                elif [ "$STRATA_ACTIVE" = true ]; then
                    s_use="running"
                fi
                smid="${MANIFEST_STRATA_ID[$sname]:-}"
                if [ -n "$smid" ]; then
                    s_man="yes ($smid)"
                else
                    s_man="no (strata models)"
                fi
                managed_rows+=("strata|$sname|$sbytes|$s_use|$s_man")
                strata_listed=$((strata_listed + 1))
            done
        fi
        if [ "$strata_listed" -eq 0 ]; then
            local strata_use="no"
            [ "$STRATA_ACTIVE" = true ] && strata_use="active"
            managed_rows+=("strata|Strata/models|$strata_disk_bytes|$strata_use|managed (strata models)")
        fi
    fi
    shopt -u nullglob

    # Helper: sort pipe-delimited rows by selected column
    # Columns: 1=provider/engine | 2=model | 3=size_bytes | 4=in_use | 5=manifest
    local -a sort_args=()
    case "$sort_by" in
        size)     sort_args=(-t'|' -k3,3nr -k1,1f -k2,2f) ;;
        provider) sort_args=(-t'|' -k1,1f -k2,2f) ;;
        model)    sort_args=(-t'|' -k2,2f -k1,1f) ;;
        in-use)   sort_args=(-t'|' -k4,4fr -k3,3nr -k1,1f) ;;
        manifest) sort_args=(-t'|' -k5,5f -k3,3nr -k1,1f) ;;
    esac

    # Sort GGUF rows (and filter by --orphans if requested)
    local -a displayed_gguf_rows=()
    if [ "${#gguf_rows[@]}" -gt 0 ]; then
        local sorted_lines
        sorted_lines=$(printf '%s\n' "${gguf_rows[@]}" | sort "${sort_args[@]}")
        local srow
        while IFS= read -r srow; do
            [ -z "$srow" ] && continue
            if [ "$only_orphans" = true ]; then
                [[ "$srow" == *"|true" ]] || continue
            fi
            displayed_gguf_rows+=("$srow")
        done <<< "$sorted_lines"
    fi

    # Sort managed rows by the same column
    if [ "${#managed_rows[@]}" -gt 0 ]; then
        local -a sorted_managed=()
        local mrow
        while IFS= read -r mrow; do
            [ -n "$mrow" ] && sorted_managed+=("$mrow")
        done < <(printf '%s\n' "${managed_rows[@]}" | sort "${sort_args[@]}")
        managed_rows=("${sorted_managed[@]}")
    fi

    # Detect broken/missing manifest entries (GGUF file_name in engine-models.json not found on disk)
    local -a missing_entries=()
    local mid expected_file
    for mid in $(printf '%s\n' "${!MANIFEST_EXPECTED_FILES[@]}" | sort); do
        expected_file="${MANIFEST_EXPECTED_FILES[$mid]}"
        if [ -z "${SEEN_DISK_FILES[$expected_file]:-}" ]; then
            missing_entries+=("${mid}|${expected_file}")
        fi
    done

    # Empty non-managed directories
    local -a empty_dirs=()
    local ed
    while IFS= read -r ed; do
        [ -n "$ed" ] && empty_dirs+=("$ed")
    done < <(find_empty_non_managed_dirs "$MODELS_ROOT_NORM" | sort)

    local grand_total_bytes=$((gguf_total_bytes + managed_total_bytes))

    # JSON output mode
    if [ "$output_json" = true ]; then
        if ! command -v jq &>/dev/null; then
            log_msg "ERROR" "jq is required for --json output"
            return "$EXIT_ERROR"
        fi

        local gguf_json="[]"
        local row prov mod sz use man rel orph
        for row in "${displayed_gguf_rows[@]}"; do
            IFS='|' read -r prov mod sz use man rel orph <<< "$row"
            gguf_json=$(jq -cn --argjson arr "$gguf_json" \
                --arg provider "$prov" \
                --arg model "$mod" \
                --arg relpath "$rel" \
                --argjson size_bytes "$sz" \
                --arg size_human "$(format_bytes "$sz")" \
                --arg in_use "$use" \
                --arg manifest "$man" \
                --argjson orphan "$orph" \
                '$arr + [{provider: $provider, model: $model, path: $relpath, size_bytes: $size_bytes, size: $size_human, in_use: $in_use, manifest: $manifest, orphan: $orphan}]')
        done

        local managed_json="[]"
        local eng rlabel hint
        for row in "${managed_rows[@]}"; do
            IFS='|' read -r eng rlabel sz use hint <<< "$row"
            managed_json=$(jq -cn --argjson arr "$managed_json" \
                --arg engine "$eng" \
                --arg model "$rlabel" \
                --argjson size_bytes "$sz" \
                --arg size_human "$(format_bytes "$sz")" \
                --arg in_use "$use" \
                --arg manifest "$hint" \
                '$arr + [{engine: $engine, model: $model, size_bytes: $size_bytes, size: $size_human, in_use: $in_use, manifest: $manifest}]')
        done

        local missing_json="[]"
        local me mmid mfile
        for me in "${missing_entries[@]}"; do
            IFS='|' read -r mmid mfile <<< "$me"
            missing_json=$(jq -cn --argjson arr "$missing_json" --arg model_id "$mmid" --arg file_name "$mfile" '$arr + [{model_id: $model_id, file_name: $file_name}]')
        done

        local empty_json="[]"
        for ed in "${empty_dirs[@]}"; do
            empty_json=$(jq -cn --argjson arr "$empty_json" --arg d "$ed" '$arr + [$d]')
        done

        local payload
        payload=$(jq -cn \
            --arg models_root "$MODELS_ROOT_NORM" \
            --argjson disk_total_bytes "${disk_total_bytes:-0}" \
            --argjson disk_avail_bytes "${disk_avail_bytes:-0}" \
            --arg disk_used_pct "$disk_used_pct" \
            --argjson gguf_models "$gguf_json" \
            --argjson managed_repos "$managed_json" \
            --argjson missing_manifest_entries "$missing_json" \
            --argjson empty_dirs "$empty_json" \
            --argjson total_bytes "$grand_total_bytes" \
            --arg total_human "$(format_bytes "$grand_total_bytes")" \
            --argjson gguf_bytes "$gguf_total_bytes" \
            --argjson managed_bytes "$managed_total_bytes" \
            --argjson ollama_disk_bytes "$ollama_disk_bytes" \
            --argjson strata_disk_bytes "$strata_disk_bytes" \
            --argjson orphan_count "$orphan_count" \
            '{
                models_root: $models_root,
                disk: {
                    total_bytes: $disk_total_bytes,
                    avail_bytes: $disk_avail_bytes,
                    used_pct: $disk_used_pct
                },
                gguf_models: $gguf_models,
                managed_repos: $managed_repos,
                missing_manifest_entries: $missing_manifest_entries,
                empty_dirs: $empty_dirs,
                summary: {
                    total_bytes: $total_bytes,
                    total: $total_human,
                    gguf_bytes: $gguf_bytes,
                    managed_bytes: $managed_bytes,
                    ollama_disk_bytes: $ollama_disk_bytes,
                    strata_disk_bytes: $strata_disk_bytes,
                    orphan_count: $orphan_count,
                    missing_manifest_count: ($missing_manifest_entries | length),
                    empty_dir_count: ($empty_dirs | length)
                }
            }')
        json_output "success" "scan" "storage" "$payload"
        return "$EXIT_SUCCESS"
    fi

    # Human-readable table output (engine-models.sh -h style)
    echo ""
    echo "═══════════════════════════════════════════════════════════════════════════════════════════════════════════════"
    echo "  STORAGE SCAN — $MODELS_ROOT_NORM"
    if [ -n "$disk_info" ]; then
        printf "  DISK — Free: %s / Total: %s (%s used)\n" \
            "$(format_bytes "$disk_avail_bytes")" \
            "$(format_bytes "$disk_total_bytes")" \
            "$disk_used_pct"
    fi
    echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
    printf "  %-18s | %-38s | %10s | %-11s | %-24s\n" "PROVIDER" "MODEL" "SIZE" "IN USE" "MANIFEST"
    echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"

    if [ "${#displayed_gguf_rows[@]}" -eq 0 ]; then
        if [ "$only_orphans" = true ]; then
            echo "  (no orphan GGUF models found)"
        else
            echo "  (no GGUF / downloaded models found)"
        fi
    else
        local row prov mod sz use man rel orph
        for row in "${displayed_gguf_rows[@]}"; do
            IFS='|' read -r prov mod sz use man rel orph <<< "$row"
            printf "  %-18s | %-38s | %10s | %-11s | %-24s\n" \
                "$(trunc_str "$prov" 18)" \
                "$(trunc_str "$mod" 38)" \
                "$(format_bytes "$sz")" \
                "$(trunc_str "$use" 11)" \
                "$(trunc_str "$man" 24)"
        done
    fi

    if [ "$only_orphans" = false ] && [ "${#managed_rows[@]}" -gt 0 ]; then
        echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
        echo "  MANAGED REPOSITORIES (use native engine commands: ollama rm / strata models)"
        echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
        local row eng rlabel sz use hint
        for row in "${managed_rows[@]}"; do
            IFS='|' read -r eng rlabel sz use hint <<< "$row"
            printf "  %-18s | %-38s | %10s | %-11s | %-24s\n" \
                "$(trunc_str "$eng" 18)" \
                "$(trunc_str "$rlabel" 38)" \
                "$(format_bytes "$sz")" \
                "$(trunc_str "$use" 11)" \
                "$(trunc_str "$hint" 24)"
        done
    fi

    if [ "${#missing_entries[@]}" -gt 0 ]; then
        echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
        echo "  MISSING FROM DISK (referenced in engine-models.json — clean up or re-download)"
        echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
        local me mmid mfile
        for me in "${missing_entries[@]}"; do
            IFS='|' read -r mmid mfile <<< "$me"
            printf "  - %-24s -> %s\n" "$mmid" "$mfile"
        done
    fi

    if [ "${#empty_dirs[@]}" -gt 0 ]; then
        echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
        echo "  EMPTY DIRECTORIES (${#empty_dirs[@]} — run: engine-storage.sh clean-empty --dry-run)"
        echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
        for ed in "${empty_dirs[@]}"; do
            echo "  - $ed"
        done
    fi

    echo "───────────────────────────────────────────────────────────────────────────────────────────────────────────────"
    printf "  TOTAL: %s  (GGUF: %s | Managed disk: %s | Orphans: %d | Missing: %d | Empty: %d)\n" \
        "$(format_bytes "$grand_total_bytes")" \
        "$(format_bytes "$gguf_total_bytes")" \
        "$(format_bytes "$managed_total_bytes")" \
        "$orphan_count" \
        "${#missing_entries[@]}" \
        "${#empty_dirs[@]}"
    echo "═══════════════════════════════════════════════════════════════════════════════════════════════════════════════"
    echo ""

    return "$EXIT_SUCCESS"
}

cmd_clean_empty() {
    local dry_run=false

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                show_help
                return "$EXIT_SUCCESS"
                ;;
            --dry-run)
                dry_run=true
                shift
                ;;
            *)
                log_msg "ERROR" "Unknown option for clean-empty: $1"
                return "$EXIT_ERROR"
                ;;
        esac
    done

    require_models_root || return $?

    if [ "$dry_run" = true ]; then
        local -a empty_dirs=()
        local rel
        while IFS= read -r rel; do
            [ -n "$rel" ] && empty_dirs+=("$rel")
        done < <(find_empty_non_managed_dirs "$MODELS_ROOT_NORM" | sort)

        if [ "${#empty_dirs[@]}" -eq 0 ]; then
            log_msg "INFO" "No empty non-managed directories found in $MODELS_ROOT_NORM"
            return "$EXIT_SUCCESS"
        fi

        log_msg "INFO" "Dry-run: ${#empty_dirs[@]} empty director(y/ies) would be removed:"
        for rel in "${empty_dirs[@]}"; do
            printf '%s\n' "$MODELS_ROOT_NORM/$rel"
        done
        return "$EXIT_SUCCESS"
    fi

    # Iteratively remove empty directories bottom-up so newly emptied parent dirs are also cleaned
    local removed_total=0
    local pass_removed rel target
    while true; do
        pass_removed=0
        while IFS= read -r rel; do
            [ -z "$rel" ] && continue
            target="$MODELS_ROOT_NORM/$rel"
            if [ "$target" = "$MODELS_ROOT_NORM" ] || [ "$target" = "/" ]; then
                continue
            fi
            if rmdir -- "$target" 2>/dev/null; then
                log_msg "INFO" "Removed empty directory: $rel"
                pass_removed=$((pass_removed + 1))
                removed_total=$((removed_total + 1))
            fi
        done < <(find_empty_non_managed_dirs "$MODELS_ROOT_NORM" | sort -r)

        [ "$pass_removed" -eq 0 ] && break
    done

    if [ "$removed_total" -eq 0 ]; then
        log_msg "INFO" "No empty non-managed directories found in $MODELS_ROOT_NORM"
    else
        log_msg "SUCCESS" "Removed $removed_total empty director(y/ies)"
    fi
    return "$EXIT_SUCCESS"
}

cmd_purge() {
    local dry_run=false
    local assume_yes=false
    local force=false
    local -a positional=()

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                show_help
                return "$EXIT_SUCCESS"
                ;;
            --dry-run)
                dry_run=true
                shift
                ;;
            -y|--yes)
                assume_yes=true
                shift
                ;;
            --force)
                force=true
                shift
                ;;
            -*)
                log_msg "ERROR" "Unknown option for purge: $1"
                return "$EXIT_ERROR"
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    if [ "${#positional[@]}" -lt 1 ]; then
        log_msg "ERROR" "Target required for purge (e.g. SC117/Qwen4-35B-A3B-abliterated-UD-GGUF)"
        show_help
        return "$EXIT_ERROR"
    fi
    if [ "${#positional[@]}" -gt 1 ]; then
        log_msg "ERROR" "Too many positional arguments for purge (expected a single <target>)"
        return "$EXIT_ERROR"
    fi

    require_models_root || return $?

    local rel_target
    if ! rel_target="$(sanitize_purge_target "${positional[0]}")"; then
        return "$EXIT_ERROR"
    fi

    # Categorically refuse deletion inside managed repositories (never bypassable)
    if is_managed_relpath "$rel_target"; then
        local rtype
        rtype="$(managed_repo_type "$rel_target")"
        log_msg "ERROR" "Direct deletion inside managed repository '$rel_target' is forbidden."
        case "$rtype" in
            ollama)
                log_msg "INFO" "Use Ollama native commands instead: ollama list  |  ollama rm <model_name>"
                ;;
            strata)
                log_msg "INFO" "Use Strata native commands instead: strata models list  |  strata models remove <model_id>"
                ;;
        esac
        return "$EXIT_ERROR"
    fi

    local target_path="$MODELS_ROOT_NORM/$rel_target"

    if [ "$target_path" = "$MODELS_ROOT_NORM" ] || [ "$target_path" = "/" ]; then
        log_msg "ERROR" "Refusing to delete unsafe path: '$target_path'"
        return "$EXIT_ERROR"
    fi

    # Verify resolved path stays strictly inside MODELS_ROOT (guards against symlinks)
    local resolved_root resolved_target
    resolved_root="$(realpath -m "$MODELS_ROOT_NORM")"
    resolved_target="$(realpath -m "$target_path")"
    if [[ "$resolved_target" != "$resolved_root/"* ]]; then
        log_msg "ERROR" "Target resolves outside MODELS_ROOT: '$resolved_target'"
        return "$EXIT_ERROR"
    fi

    if [ ! -e "$target_path" ]; then
        log_msg "WARN" "Target not found: $target_path"
        return "$EXIT_NOT_FOUND"
    fi

    # Refuse purging an entire provider directory (must delete one model at a time)
    if [[ "$rel_target" != *"/"* ]] && [ -d "$target_path" ]; then
        local has_direct_files has_subdirs
        has_direct_files=$(find "$target_path" -maxdepth 1 -type f -print -quit 2>/dev/null || true)
        has_subdirs=$(find "$target_path" -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null || true)
        if [ -z "$has_direct_files" ] && [ -n "$has_subdirs" ]; then
            log_msg "ERROR" "Refusing to purge provider directory '$rel_target': delete one model at a time."
            log_msg "INFO" "Models inside '$rel_target':"
            local sub
            for sub in "$target_path"/*; do
                [ -d "$sub" ] && log_msg "INFO" "  engine-storage.sh purge $rel_target/$(basename "$sub")"
            done
            return "$EXIT_ERROR"
        fi
    fi

    # Check manifest and active engine references
    load_manifest_refs
    detect_active_models
    inspect_path_refs "$target_path"

    if [ -n "$MATCHED_ACTIVE_ENGINES" ]; then
        log_msg "ERROR" "Refusing to purge '$rel_target': currently loaded in active engine(s): $MATCHED_ACTIVE_ENGINES"
        log_msg "INFO" "Unload or stop the engine first."
        return "$EXIT_ERROR"
    fi

    if [ -n "$MATCHED_MANIFEST_IDS" ] && [ "$force" = false ]; then
        log_msg "ERROR" "Refusing to purge '$rel_target': referenced in engine-models.json by: $MATCHED_MANIFEST_IDS"
        log_msg "INFO" "Remove these model_id(s) from engine-models.json first, or pass --force to override."
        return "$EXIT_ERROR"
    fi

    local bytes human_size
    bytes="$(get_size_bytes "$target_path")"
    human_size="$(format_bytes "$bytes")"

    if [ "$dry_run" = true ]; then
        log_msg "INFO" "Dry-run: would delete '$target_path' ($human_size)"
        if [ -n "$MATCHED_MANIFEST_IDS" ]; then
            log_msg "WARN" "Alignment note: removing this target would leave broken entries in engine-models.json: $MATCHED_MANIFEST_IDS"
        fi
        printf '%s\n' "$target_path"
        return "$EXIT_SUCCESS"
    fi

    # Explicit confirmation unless --yes is passed
    if [ "$assume_yes" = false ]; then
        if [ ! -t 0 ]; then
            log_msg "ERROR" "Interactive confirmation required. Re-run with --yes (or --dry-run to preview)."
            return "$EXIT_ERROR"
        fi
        printf "Delete '%s' (%s)? [y/N]: " "$rel_target" "$human_size" >&2
        local reply
        read -r reply
        case "${reply,,}" in
            y|yes) ;;
            *)
                log_msg "INFO" "Purge cancelled by user."
                return "$EXIT_SUCCESS"
                ;;
        esac
    fi

    log_msg "WARN" "Deleting '$target_path' ($human_size)..."
    rm -rf -- "$target_path"

    # Clean up empty parent directories up to MODELS_ROOT (never MODELS_ROOT itself)
    local parent_dir
    parent_dir="$(dirname "$target_path")"
    while [ "$parent_dir" != "$MODELS_ROOT_NORM" ] && [[ "$parent_dir" == "$MODELS_ROOT_NORM/"* ]]; do
        if rmdir -- "$parent_dir" 2>/dev/null; then
            log_msg "INFO" "Removed empty parent directory: ${parent_dir#"$MODELS_ROOT_NORM"/}"
            parent_dir="$(dirname "$parent_dir")"
        else
            break
        fi
    done

    log_msg "SUCCESS" "Purged '$rel_target' ($human_size freed)"

    if [ -n "$MATCHED_MANIFEST_IDS" ]; then
        log_msg "WARN" "Manifest alignment: remove or update these now-broken model_id(s) in engine-models.json: $MATCHED_MANIFEST_IDS"
    fi

    return "$EXIT_SUCCESS"
}

# ============================================================================
# MAIN
# ============================================================================

if [ $# -lt 1 ]; then
    show_help
    exit "$EXIT_ERROR"
fi

COMMAND="$1"
shift

case "$COMMAND" in
    "scan"|"status")
        cmd_scan "$@"
        exit $?
        ;;
    "clean-empty")
        cmd_clean_empty "$@"
        exit $?
        ;;
    "purge")
        cmd_purge "$@"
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
