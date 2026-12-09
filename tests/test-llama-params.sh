#!/bin/bash
# Run with: bash tests/test-llama-params.sh
# Isolated mock tests for llama/start.sh and llama/load.sh (no live llama-server required).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

mkdir -p "$FIXTURE/llama" "$FIXTURE/bin" "$FIXTURE/models" "$FIXTURE/logs" "$FIXTURE/engines/llama"
cp "$ROOT/engine-common.sh" "$FIXTURE/"
cp "$ROOT/llama/llama-api.sh" "$ROOT/llama/start.sh" "$ROOT/llama/stop.sh" "$ROOT/llama/load.sh" "$FIXTURE/llama/"
chmod +x "$FIXTURE/llama/"*.sh

touch "$FIXTURE/models/gemma4.gguf" "$FIXTURE/models/mmproj.gguf"

# Mock curl so llama_running() succeeds immediately
cat > "$FIXTURE/bin/curl" <<'MOCK'
#!/bin/bash
printf '{"default_generation_settings":{"n_ctx":8192}}\n'
MOCK

# Mock pkill / taskkill.exe for stop.sh
cat > "$FIXTURE/bin/pkill" <<'MOCK'
#!/bin/bash
exit 0
MOCK

cat > "$FIXTURE/bin/taskkill.exe" <<'MOCK'
#!/bin/bash
exit 0
MOCK

# Mock wslpath and powershell.exe for WSL2 test
cat > "$FIXTURE/bin/wslpath" <<'MOCK'
#!/bin/bash
printf 'C:\\Models\\%s\n' "$(basename "$2")"
MOCK

cat > "$FIXTURE/bin/powershell.exe" <<'MOCK'
#!/bin/bash
# Copy generated llama-serve.ps1 for assertion
cp "$PWD/llama-serve.ps1" "$LLAMA_TEST_PS1_CAPTURE"
MOCK

# Mock llama-server binary (used on both Linux and WSL2; supports --help modes)
cat > "$FIXTURE/engines/llama/llama-server" <<'MOCK'
#!/bin/bash
if [ "${1:-}" = "--help" ]; then
    case "${LLAMA_TEST_HELP_MODE:-modern}" in
        modern)
            cat <<'HELP'
  -fa, --flash-attn [on|off|auto]   set Flash Attention use
  --sleep-idle-seconds N            sleep after N seconds idle
HELP
            ;;
        legacy)
            cat <<'HELP'
  -fa, --flash-attn                 enable Flash Attention
HELP
            ;;
    esac
    exit 0
fi
printf '%s\n' "$@" > "$LLAMA_TEST_ARGS_CAPTURE"
MOCK

chmod +x "$FIXTURE/bin/"* "$FIXTURE/engines/llama/llama-server"

# Fixture models covering RAG default, chat variant, and extra_params override
cat > "$FIXTURE/engine-models.json" <<'JSON'
[
  {
    "model_id": "gemma4-12B",
    "base_ctx": 8192,
    "file_name": "gemma4.gguf",
    "mmproj_file": "mmproj.gguf",
    "params": {
      "users": 2,
      "ttl": "30m",
      "thinking": "off",
      "tools": false
    },
    "engines": {
      "llama": {
        "extra_params": {
          "-ub": "1024",
          "-b": "2048"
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
      "ttl": "-1",
      "flash_attention": false,
      "kv_cache": "q8_0"
    },
    "engines": {
      "llama": {
        "extra_params": {
          "-ctk": "q4_0",
          "--reasoning": "off"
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
DEFAULT_USERS="1"
DEFAULT_TTL="30m"
DEFAULT_KV_CACHE="q8_0"
DEFAULT_FLASH_ATTN="true"
DEFAULT_THINKING="off"
DEFAULT_TOOLS="false"
DEFAULT_GPU_LAYERS="99"
LLAMA_BIND="0.0.0.0"
LLAMA_PORT="12345"
LLAMA_HEALTH_CHECK="default_generation_settings"
LOG_DIR="./logs"
EXIT_SUCCESS=0
EXIT_ERROR=1
EXIT_NOT_FOUND=2
CONF
}

export PATH="$FIXTURE/bin:$PATH"
export LLAMA_START_ATTEMPTS=1
export LLAMA_START_SLEEP=0

wait_for_file() {
    local f="$1" i=0
    while [ ! -s "$f" ] && [ $i -lt 20 ]; do
        sleep 0.05
        i=$((i + 1))
    done
    [ -s "$f" ]
}

# ── Test 1: Linux + modern llama-server ──────────────────────────────────────
write_conf "linux"
export LLAMA_TEST_HELP_MODE="modern"
export LLAMA_TEST_ARGS_CAPTURE="$FIXTURE/args1.txt"
rm -f "$LLAMA_TEST_ARGS_CAPTURE"

out=$(bash "$FIXTURE/llama/start.sh" "gemma4-12B" 2>"$FIXTURE/stderr1.txt")
jq -e '.status == "success" and .action == "start" and .engine == "llama"' <<< "$out" >/dev/null
wait_for_file "$LLAMA_TEST_ARGS_CAPTURE"

args_flat=$(tr '\n' ' ' < "$LLAMA_TEST_ARGS_CAPTURE")
[[ "$args_flat" == *"--ctx-size 16384"* ]]
[[ "$args_flat" == *"--parallel 2"* ]]
[[ "$args_flat" == *"--n-gpu-layers 99"* ]]
[[ "$args_flat" == *"-ctk q8_0 -ctv q8_0"* ]]
[[ "$args_flat" == *"--flash-attn on"* ]]
[[ "$args_flat" == *"--reasoning off"* ]]
[[ "$args_flat" == *"--sleep-idle-seconds 1800"* ]]
[[ "$args_flat" == *"--mmproj $FIXTURE/models/mmproj.gguf"* ]]
[[ "$args_flat" == *"-ub 1024"* ]]
[[ "$args_flat" == *"-b 2048"* ]]
[[ "$args_flat" != *"--jinja"* ]]
printf 'PASS llama: Linux modern flags & standardized params\n'

# ── Test 2: Linux + legacy llama-server (boolean --flash-attn, no idle sleep) ─
export LLAMA_TEST_HELP_MODE="legacy"
export LLAMA_TEST_ARGS_CAPTURE="$FIXTURE/args2.txt"
rm -f "$LLAMA_TEST_ARGS_CAPTURE"

out=$(bash "$FIXTURE/llama/start.sh" "gemma4-12B" 2>"$FIXTURE/stderr2.txt")
jq -e '.status == "success"' <<< "$out" >/dev/null
wait_for_file "$LLAMA_TEST_ARGS_CAPTURE"

args_flat=$(tr '\n' ' ' < "$LLAMA_TEST_ARGS_CAPTURE")
[[ "$args_flat" == *"--flash-attn "* ]]
[[ "$args_flat" != *"--flash-attn on"* ]]
[[ "$args_flat" != *"--sleep-idle-seconds"* ]]
grep -q "does not support --sleep-idle-seconds" "$FIXTURE/stderr2.txt"
printf 'PASS llama: legacy binary flag detection & safe TTL fallback\n'

# ── Test 3: Tagged :chat model + extra_params override without duplicates ────
export LLAMA_TEST_HELP_MODE="modern"
export LLAMA_TEST_ARGS_CAPTURE="$FIXTURE/args3.txt"
rm -f "$LLAMA_TEST_ARGS_CAPTURE"

out=$(bash "$FIXTURE/llama/start.sh" "gemma4-12B:chat" "3" 2>"$FIXTURE/stderr3.txt")
jq -e '.status == "success"' <<< "$out" >/dev/null
wait_for_file "$LLAMA_TEST_ARGS_CAPTURE"

args_flat=$(tr '\n' ' ' < "$LLAMA_TEST_ARGS_CAPTURE")
[[ "$args_flat" == *"--parallel 3"* ]]
[[ "$args_flat" == *"--ctx-size 24576"* ]]
[[ "$args_flat" == *"--jinja"* ]]
[[ "$args_flat" != *"--flash-attn"* ]]
[[ "$args_flat" != *"--sleep-idle-seconds"* ]]
# extra_params overrides -ctk and --reasoning cleanly without duplicates
[ "$(grep -cx -- '-ctk' "$LLAMA_TEST_ARGS_CAPTURE")" -eq 1 ]
[ "$(grep -cx -- '--reasoning' "$LLAMA_TEST_ARGS_CAPTURE")" -eq 1 ]
[[ "$args_flat" == *"-ctk q4_0"* ]]
[[ "$args_flat" == *"-ctv q8_0"* ]]
[[ "$args_flat" == *"--reasoning off"* ]]
printf 'PASS llama: tagged :chat + extra_params override precedence\n'

# ── Test 4: WSL2 mode generates llama-serve.ps1 with standardized flags ──────
write_conf "wsl"
export LLAMA_TEST_HELP_MODE="modern"
export LLAMA_TEST_PS1_CAPTURE="$FIXTURE/ps1_capture.ps1"
rm -f "$LLAMA_TEST_PS1_CAPTURE"

out=$(bash "$FIXTURE/llama/start.sh" "gemma4-12B" 2>"$FIXTURE/stderr4.txt")
jq -e '.status == "success"' <<< "$out" >/dev/null
wait_for_file "$LLAMA_TEST_PS1_CAPTURE"

ps1_content=$(cat "$LLAMA_TEST_PS1_CAPTURE")
[[ "$ps1_content" == *'C:\Models\gemma4.gguf'* ]]
[[ "$ps1_content" == *'--flash-attn on'* ]]
[[ "$ps1_content" == *'--sleep-idle-seconds 1800'* ]]
[[ "$ps1_content" == *'--reasoning off'* ]]
printf 'PASS llama: WSL2 PowerShell launcher generation\n'

# ── Test 5: llama/load.sh returns a single valid JSON object ─────────────────
write_conf "linux"
export LLAMA_TEST_ARGS_CAPTURE="$FIXTURE/args5.txt"
rm -f "$LLAMA_TEST_ARGS_CAPTURE"

out=$(bash "$FIXTURE/llama/load.sh" "gemma4-12B" 2>"$FIXTURE/stderr5.txt")
# jq -s 'length == 1' proves stdout contains exactly ONE JSON document
jq -se 'length == 1 and .[0].status == "success" and .[0].engine == "llama"' <<< "$out" >/dev/null
printf 'PASS llama: load.sh emits single valid JSON envelope\n'

printf 'All llama.cpp parameter tests passed!\n'
