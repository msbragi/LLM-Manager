#!/bin/bash
# Run with: bash tests/test-params-resolver.sh
# Isolated unit tests for ttl_to_seconds() and resolve_model_params().
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

ENGINE_COMMON_LOADED=""
OS_TYPE=linux
source "$ROOT_DIR/engine-common.sh"

# ── 1. ttl_to_seconds() tests ────────────────────────────────────────────────

check_ttl() {
    local name="$1" input="$2" expected="$3" expected_rc="$4"
    local actual="" rc=0
    actual=$(ttl_to_seconds "$input" 2>/dev/null) || rc=$?
    if [ "$actual" != "$expected" ] || [ "$rc" -ne "$expected_rc" ]; then
        printf 'FAIL ttl [%s]: input=%q actual=%q rc=%s (expected %q rc=%s)\n' \
            "$name" "$input" "$actual" "$rc" "$expected" "$expected_rc" >&2
        exit 1
    fi
    printf 'PASS ttl: %s\n' "$name"
}

check_ttl "minutes"         "30m"    "1800" 0
check_ttl "hours"           "2h"     "7200" 0
check_ttl "seconds suffix"  "45s"    "45"   0
check_ttl "plain integer"   "120"    "120"  0
check_ttl "zero"            "0"      "0"    0
check_ttl "infinite"        "-1"     "-1"   0
check_ttl "trimmed upper"   " 15M "  "900"  0
check_ttl "leading zero"    "08m"    "480"  0
check_ttl "empty invalid"   ""       ""     1
check_ttl "text invalid"    "abc"    ""     1
check_ttl "negative unit"   "-5m"    ""     1
check_ttl "unknown unit"    "10d"    ""     1

# ── 2. resolve_model_params() fixture tests ──────────────────────────────────

cat > "$TEST_TMP/engine-models.json" <<'JSON'
[
  {
    "model_id": "legacy-model",
    "base_ctx": 4096,
    "file_name": "legacy.gguf",
    "common": {
      "mmproj_file": "legacy-mmproj.gguf"
    },
    "engines": {
      "ollama": {
        "loader": "gguf",
        "ollama_name": "legacy",
        "mmproj_file": "ollama-mmproj.gguf"
      },
      "llama": {
        "base_ctx": 2048,
        "n_gpu_layers": 32,
        "extra_params": {
          "-b": "1024"
        }
      }
    }
  },
  {
    "model_id": "gemma4-12B",
    "base_ctx": 8192,
    "file_name": "gemma4.gguf",
    "mmproj_file": "top-mmproj.gguf",
    "params": {
      "users": 2,
      "ttl": "15m",
      "thinking": "off",
      "tools": false,
      "kv_cache": "f16",
      "flash_attention": false,
      "gpu_layers": 0
    },
    "engines": {
      "ollama": {
        "loader": "gguf",
        "ollama_name": "gemma4-12B",
        "extra_params": {
          "temperature": 0.1
        }
      },
      "llama": {
        "extra_params": {
          "-ub": "1024"
        }
      }
    }
  },
  {
    "model_id": "gemma4-12B:chat",
    "base_ctx": 8192,
    "file_name": "gemma4.gguf",
    "params": {
      "thinking": "on",
      "tools": true,
      "ttl": "-1"
    },
    "engines": {
      "ollama": {
        "loader": "gguf",
        "ollama_name": "gemma4-12B:chat",
        "params": {
          "ttl": "1h"
        },
        "extra_params": {
          "temperature": 0.7
        }
      },
      "llama": {
        "extra_params": {}
      }
    }
  },
  {
    "model_id": "bad-ttl-model",
    "base_ctx": 4096,
    "file_name": "bad.gguf",
    "params": {
      "ttl": "invalid"
    },
    "engines": {}
  }
]
JSON

# Point resolver at fixture directory and set defaults
COMMON_DIR="$TEST_TMP"
EXIT_SUCCESS=0
EXIT_ERROR=1
EXIT_NOT_FOUND=2
DEFAULT_USERS="1"
DEFAULT_TTL="30m"
DEFAULT_KV_CACHE="q8_0"
DEFAULT_FLASH_ATTN="true"
DEFAULT_THINKING="off"
DEFAULT_TOOLS="false"
DEFAULT_GPU_LAYERS="99"

# 2a. Legacy model on llama: inherits defaults + legacy engine overrides + common.mmproj_file
out=$(resolve_model_params "legacy-model" "llama" 2>/dev/null)
jq -e '
  .model_id == "legacy-model" and
  .engine == "llama" and
  .base_ctx == 2048 and
  .users == 1 and
  .max_ctx == 2048 and
  .ttl == "30m" and
  .ttl_seconds == 1800 and
  .thinking == "off" and
  .tools == false and
  .kv_cache == "q8_0" and
  .flash_attention == true and
  .gpu_layers == 32 and
  .mmproj_file == "legacy-mmproj.gguf" and
  .extra_params["-b"] == "1024"
' <<< "$out" >/dev/null
printf 'PASS resolve: legacy model (llama)\n'

# 2b. Legacy model on ollama: engine-level mmproj_file wins over common.mmproj_file
out=$(resolve_model_params "legacy-model" "ollama" 2>/dev/null)
jq -e '
  .base_ctx == 4096 and
  .max_ctx == 4096 and
  .gpu_layers == 99 and
  .mmproj_file == "ollama-mmproj.gguf" and
  .extra_params == {}
' <<< "$out" >/dev/null
printf 'PASS resolve: legacy model (ollama)\n'

# 2c. Model params override defaults, including falsy values (false, 0)
out=$(resolve_model_params "gemma4-12B" "ollama" 2>/dev/null)
jq -e '
  .users == 2 and
  .max_ctx == 16384 and
  .ttl == "15m" and
  .ttl_seconds == 900 and
  .thinking == "off" and
  .tools == false and
  .kv_cache == "f16" and
  .flash_attention == false and
  .gpu_layers == 0 and
  .mmproj_file == "top-mmproj.gguf" and
  .extra_params.temperature == 0.1
' <<< "$out" >/dev/null
printf 'PASS resolve: falsy overrides (false/0) preserved\n'

# 2d. CLI users overrides model params.users and scales max_ctx
out=$(resolve_model_params "gemma4-12B" "llama" "4" 2>/dev/null)
jq -e '.users == 4 and .max_ctx == 32768 and .extra_params["-ub"] == "1024"' <<< "$out" >/dev/null
printf 'PASS resolve: CLI users override\n'

# 2e. Tagged model lookup + engine-level params override
out=$(resolve_model_params "gemma4-12B:chat" "ollama" 2>/dev/null)
jq -e '
  .model_id == "gemma4-12B:chat" and
  .thinking == "on" and
  .tools == true and
  .ttl == "1h" and
  .ttl_seconds == 3600 and
  .extra_params.temperature == 0.7
' <<< "$out" >/dev/null
out=$(resolve_model_params "gemma4-12B:chat" "llama" 2>/dev/null)
jq -e '.ttl == "-1" and .ttl_seconds == -1 and .thinking == "on" and .tools == true' <<< "$out" >/dev/null
printf 'PASS resolve: tagged model (:chat)\n'

# 2f. Error cases: missing model, invalid CLI users, invalid TTL
rc=0
resolve_model_params "does-not-exist" "ollama" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq "$EXIT_NOT_FOUND" ] || { echo "FAIL: expected EXIT_NOT_FOUND, got $rc" >&2; exit 1; }

rc=0
resolve_model_params "gemma4-12B" "llama" "0" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq "$EXIT_ERROR" ] || { echo "FAIL: expected EXIT_ERROR for users=0, got $rc" >&2; exit 1; }

rc=0
resolve_model_params "bad-ttl-model" "llama" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq "$EXIT_ERROR" ] || { echo "FAIL: expected EXIT_ERROR for bad TTL, got $rc" >&2; exit 1; }
printf 'PASS resolve: error handling\n'

# ── 3. Sanity check against real repo engine.conf & engine-models.json ───────

COMMON_DIR="$ROOT_DIR"
load_config 2>/dev/null
out=$(resolve_model_params "gemma4-12B" "ollama" 2>/dev/null)
jq -e '.model_id == "gemma4-12B" and .base_ctx == 8192 and .ttl == "30m" and .ttl_seconds == 1800 and .thinking == "off" and .tools == false' <<< "$out" >/dev/null
out=$(resolve_model_params "granite4-350m" "llama" 2>/dev/null)
jq -e '.model_id == "granite4-350m" and .base_ctx == 1024 and .users == 1 and .max_ctx == 1024' <<< "$out" >/dev/null
printf 'PASS resolve: real repo config & models\n'

# ── 4. engine-config.sh and engine-models.sh JSON schema checks ──────────────

cfg_out=$(bash "$ROOT_DIR/engine-config.sh" 2>/dev/null)
jq -e '
  .status == "success" and
  .action == "config" and
  .data.defaults.users == 1 and
  .data.defaults.ttl == "30m" and
  .data.defaults.kv_cache == "q8_0" and
  .data.defaults.flash_attention == true and
  .data.defaults.thinking == "off" and
  .data.defaults.tools == false and
  .data.defaults.gpu_layers == 99 and
  .data.defaults.ollama_max_loaded_models == 3
' <<< "$cfg_out" >/dev/null
printf 'PASS config: defaults exposed in JSON\n'

models_out=$(bash "$ROOT_DIR/engine-models.sh" 2>/dev/null)
jq -e '
  .status == "success" and
  .action == "models" and
  (.data.models | length) > 0 and
  (.data.models | all(has("params") and (.params | type == "object"))) and
  (.data.models[] | select(.model_id == "gemma4-12B") | .params.thinking == "off" and .params.tools == false)
' <<< "$models_out" >/dev/null
printf 'PASS models: params exposed in JSON\n'

printf 'All parameter resolver tests passed!\n'
