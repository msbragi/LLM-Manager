#!/bin/bash
# Run with: bash tests/test-ollama-params.sh
# Isolated mock tests for ollama/ollama-api.sh and ollama/load.sh (no live Ollama server required).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

mkdir -p "$FIXTURE/ollama" "$FIXTURE/bin" "$FIXTURE/models" "$FIXTURE/logs" "$FIXTURE/engines/ollama"
cp "$ROOT/engine-common.sh" "$ROOT/engine-templates.json" "$FIXTURE/"
cp "$ROOT/ollama/ollama-api.sh" "$ROOT/ollama/load.sh" "$ROOT/ollama/ollama-win.ps1" "$FIXTURE/ollama/"
chmod +x "$FIXTURE/ollama/"*.sh

touch "$FIXTURE/models/gemma4.gguf" "$FIXTURE/models/mmproj.gguf"

# Mock ollama binary: records inherited environment & args
cat > "$FIXTURE/engines/ollama/ollama" <<'MOCK'
#!/bin/bash
if [ -n "${OLLAMA_TEST_ENV_CAPTURE:-}" ]; then
    env | grep -E '^OLLAMA_' | sort > "$OLLAMA_TEST_ENV_CAPTURE"
fi
if [ -n "${OLLAMA_TEST_CMD_CAPTURE:-}" ]; then
    printf '%s\n' "$@" > "$OLLAMA_TEST_CMD_CAPTURE"
fi
if [ "${1:-}" = "create" ] && [ "${3:-}" = "-f" ] && [ -n "${OLLAMA_TEST_MODELFILE_CAPTURE:-}" ]; then
    cp "$4" "$OLLAMA_TEST_MODELFILE_CAPTURE"
fi
MOCK

# Mock curl: returns empty tags (so provisioning runs) and captures /api/generate POST payloads
cat > "$FIXTURE/bin/curl" <<'MOCK'
#!/bin/bash
args="$*"
if [[ "$args" == *"/api/tags"* ]]; then
    printf '{"models":[]}\n'
    exit 0
fi
if [[ "$args" == *"/api/generate"* ]]; then
    prev=""
    for tok in "$@"; do
        if [ "$prev" = "-d" ]; then
            printf '%s\n' "$tok" > "$OLLAMA_TEST_PRELOAD_CAPTURE"
        fi
        prev="$tok"
    done
    printf '{"done":true}\n'
    exit 0
fi
printf 'Ollama is running\n'
MOCK

# Mock wslpath and powershell.exe for WSL2 env-forwarding test
cat > "$FIXTURE/bin/wslpath" <<'MOCK'
#!/bin/bash
printf 'C:\\Path\\%s\n' "$(basename "$2")"
MOCK

cat > "$FIXTURE/bin/powershell.exe" <<'MOCK'
#!/bin/bash
printf '%s\n' "$@" > "$OLLAMA_TEST_PS_CAPTURE"
MOCK

chmod +x "$FIXTURE/bin/"* "$FIXTURE/engines/ollama/ollama"

cat > "$FIXTURE/engine-models.json" <<'JSON'
[
  {
    "model_id": "gemma4-12B",
    "base_ctx": 8192,
    "file_name": "gemma4.gguf",
    "family": "gemma",
    "mmproj_file": "mmproj.gguf",
    "params": {
      "users": 2,
      "ttl": "15m",
      "thinking": "off",
      "tools": false
    },
    "engines": {
      "ollama": {
        "loader": "gguf",
        "ollama_name": "gemma4-12B",
        "extra_params": {
          "temperature": 0.1,
          "num_batch": 512,
          "stop": ["<custom_stop>"]
        }
      }
    }
  },
  {
    "model_id": "gemma4-12B:chat",
    "base_ctx": 8192,
    "file_name": "gemma4.gguf",
    "family": "gemma",
    "params": {
      "thinking": "on",
      "tools": true,
      "ttl": "-1",
      "gpu_layers": 50
    },
    "engines": {
      "ollama": {
        "loader": "gguf",
        "ollama_name": "gemma4-12B:chat",
        "extra_params": {
          "num_ctx": 12000,
          "temperature": 0.7
        }
      }
    }
  }
]
JSON

write_conf() {
    local os_type="$1"
    cat > "$FIXTURE/engine.conf" <<CONF
OS_TYPE="$os_type"
WSL_NAT="false"
BASE_DIR="$FIXTURE/engines"
WIN_DIR="/mnt/c/Windows"
MODELS_ROOT="$FIXTURE/models"
VALID_ENGINES="ollama llama"
DEFAULT_USERS="2"
DEFAULT_TTL="20m"
DEFAULT_KV_CACHE="q8_0"
DEFAULT_FLASH_ATTN="true"
DEFAULT_THINKING="off"
DEFAULT_TOOLS="false"
DEFAULT_GPU_LAYERS="99"
OLLAMA_BIND="0.0.0.0"
OLLAMA_PORT="1234"
OLLAMA_MAX_LOADED_MODELS="2"
OLLAMA_HEALTH_CHECK="Ollama is running"
LOG_DIR="$FIXTURE/logs"
EXIT_SUCCESS=0
EXIT_ERROR=1
EXIT_NOT_FOUND=2
CONF
}

export PATH="$FIXTURE/bin:$PATH"

wait_for_file() {
    local f="$1" i=0
    while [ ! -s "$f" ] && [ $i -lt 20 ]; do
        sleep 0.05
        i=$((i + 1))
    done
    [ -s "$f" ]
}

# ── Test 1: Linux ollama_execute exports all OLLAMA_* env vars ───────────────
write_conf "linux"
export OLLAMA_TEST_ENV_CAPTURE="$FIXTURE/env_linux.txt"
rm -f "$OLLAMA_TEST_ENV_CAPTURE"

(
    set +u
    ENGINE_COMMON_LOADED=""
    source "$FIXTURE/ollama/ollama-api.sh" 2>/dev/null
    ollama_execute "serve" 2>/dev/null
)
wait_for_file "$OLLAMA_TEST_ENV_CAPTURE"

grep -qx 'OLLAMA_HOST=0.0.0.0:1234' "$OLLAMA_TEST_ENV_CAPTURE"
grep -qx "OLLAMA_MODELS=$FIXTURE/models" "$OLLAMA_TEST_ENV_CAPTURE"
grep -qx 'OLLAMA_KEEP_ALIVE=20m' "$OLLAMA_TEST_ENV_CAPTURE"
grep -qx 'OLLAMA_NUM_PARALLEL=2' "$OLLAMA_TEST_ENV_CAPTURE"
grep -qx 'OLLAMA_MAX_LOADED_MODELS=2' "$OLLAMA_TEST_ENV_CAPTURE"
grep -qx 'OLLAMA_FLASH_ATTENTION=1' "$OLLAMA_TEST_ENV_CAPTURE"
grep -qx 'OLLAMA_KV_CACHE_TYPE=q8_0' "$OLLAMA_TEST_ENV_CAPTURE"
grep -qx 'OLLAMA_ORIGINS=\*' "$OLLAMA_TEST_ENV_CAPTURE"
printf 'PASS ollama: Linux env exports\n'

# ── Test 2: WSL2 ollama_execute passes standardized args to ollama-win.ps1 ───
write_conf "wsl"
export OLLAMA_TEST_PS_CAPTURE="$FIXTURE/ps_wsl.txt"
rm -f "$OLLAMA_TEST_PS_CAPTURE"

(
    set +u
    ENGINE_COMMON_LOADED=""
    source "$FIXTURE/ollama/ollama-api.sh" 2>/dev/null
    ollama_execute "serve" 2>/dev/null
)
wait_for_file "$OLLAMA_TEST_PS_CAPTURE"

ps_flat=$(tr '\n' ' ' < "$OLLAMA_TEST_PS_CAPTURE")
[[ "$ps_flat" == *"-KeepAlive 20m"* ]]
[[ "$ps_flat" == *"-NumParallel 2"* ]]
[[ "$ps_flat" == *"-MaxLoadedModels 2"* ]]
[[ "$ps_flat" == *"-FlashAttention 1"* ]]
[[ "$ps_flat" == *"-KvCacheType q8_0"* ]]
printf 'PASS ollama: WSL2 PowerShell arg forwarding\n'

# ── Test 3: load.sh (RAG default, tools=false) Modelfile + preload JSON ──────
write_conf "linux"
export OLLAMA_TEST_MODELFILE_CAPTURE="$FIXTURE/modelfile_rag.txt"
export OLLAMA_TEST_PRELOAD_CAPTURE="$FIXTURE/preload_rag.json"
rm -f "$OLLAMA_TEST_MODELFILE_CAPTURE" "$OLLAMA_TEST_PRELOAD_CAPTURE"

out=$(bash "$FIXTURE/ollama/load.sh" "gemma4-12B" 2>"$FIXTURE/stderr3.txt")
jq -e '.status == "success" and .action == "load" and .engine == "ollama"' <<< "$out" >/dev/null

grep -qx "FROM $FIXTURE/models/gemma4.gguf" "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx "FROM $FIXTURE/models/mmproj.gguf" "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -q '^TEMPLATE ' "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx 'PARAMETER num_ctx 16384' "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx 'PARAMETER num_gpu 99' "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx 'PARAMETER temperature 0.1' "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx 'PARAMETER num_batch 512' "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx 'PARAMETER stop "<custom_stop>"' "$OLLAMA_TEST_MODELFILE_CAPTURE"

jq -e '
  .model == "gemma4-12B" and
  .stream == false and
  .keep_alive == "15m" and
  .options.num_ctx == 16384
' "$OLLAMA_TEST_PRELOAD_CAPTURE" >/dev/null
printf 'PASS ollama: RAG Modelfile + extra_params + preload TTL\n'

# ── Test 4: load.sh (tagged :chat, tools=true, ttl=-1, CLI users=3) ──────────
export OLLAMA_TEST_MODELFILE_CAPTURE="$FIXTURE/modelfile_chat.txt"
export OLLAMA_TEST_PRELOAD_CAPTURE="$FIXTURE/preload_chat.json"
rm -f "$OLLAMA_TEST_MODELFILE_CAPTURE" "$OLLAMA_TEST_PRELOAD_CAPTURE"

out=$(bash "$FIXTURE/ollama/load.sh" "gemma4-12B:chat" "3" 2>"$FIXTURE/stderr4.txt")
jq -e '.status == "success"' <<< "$out" >/dev/null

# tools=true must NOT inject TEMPLATE override
! grep -q '^TEMPLATE ' "$OLLAMA_TEST_MODELFILE_CAPTURE"
# extra_params num_ctx overrides standardized num_ctx without duplication
[ "$(grep -c '^PARAMETER num_ctx ' "$OLLAMA_TEST_MODELFILE_CAPTURE")" -eq 1 ]
grep -qx 'PARAMETER num_ctx 12000' "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx 'PARAMETER num_gpu 50' "$OLLAMA_TEST_MODELFILE_CAPTURE"
grep -qx 'PARAMETER temperature 0.7' "$OLLAMA_TEST_MODELFILE_CAPTURE"

# Preload sends numeric keep_alive=-1 and CLI users=3 scaled num_ctx=24576
jq -e '
  .model == "gemma4-12B:chat" and
  .keep_alive == -1 and
  (.keep_alive | type) == "number" and
  .options.num_ctx == 24576
' "$OLLAMA_TEST_PRELOAD_CAPTURE" >/dev/null
printf 'PASS ollama: :chat tools=true template preservation + numeric keep_alive\n'

printf 'All Ollama parameter tests passed!\n'
