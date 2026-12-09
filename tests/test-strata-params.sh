#!/bin/bash
# Run with: bash tests/test-strata-params.sh
# Isolated mock tests for strata/strata-api.sh (no live strata server required).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE=$(mktemp -d)
trap 'rm -rf "$FIXTURE"' EXIT

mkdir -p "$FIXTURE/strata" "$FIXTURE/models" "$FIXTURE/logs" "$FIXTURE/engines/strata" "$FIXTURE/bin"
cp "$ROOT/engine-common.sh" "$FIXTURE/"
cp "$ROOT/strata/strata-api.sh" "$FIXTURE/strata/"
cp "$ROOT/strata/start.sh" "$ROOT/strata/stop.sh" "$ROOT/strata/status.sh" \
   "$ROOT/strata/show.sh" "$ROOT/strata/unload.sh" "$FIXTURE/strata/"
chmod +x "$FIXTURE/strata/"*.sh

# Fixture models: the real qwen4 entry + a no-strata-block model + an
# extra_params override model, and a boolean+value extra_params model
cat > "$FIXTURE/engine-models.json" <<'JSON'
[
  {
    "model_id": "qwen4-35b-a3b",
    "display_name": "Qwen4-35B-A3B (Strata)",
    "family": "qwen",
    "base_ctx": 65536,
    "file_name": null,
    "params": {
      "thinking": "off",
      "tools": true
    },
    "engines": {
      "strata": {
        "loader": "pack",
        "strata_model_id": "qwen4-35b-a3b-balanced",
        "preset": "",
        "model": "balanced",
        "family": "qwen4-35b-a3b",
        "ple": "q4",
        "vision": "off",
        "effort": "low",
        "context": "64k",
        "parallel": 1,
        "extra_params": {}
      }
    }
  },
  {
    "model_id": "nostrata-model",
    "base_ctx": 4096,
    "file_name": null,
    "params": {},
    "engines": {}
  },
  {
    "model_id": "extra-model",
    "base_ctx": 4096,
    "file_name": null,
    "params": {},
    "engines": {
      "strata": {
        "strata_model_id": "extra-balanced",
        "preset": "",
        "model": "balanced",
        "family": "qwen4-35b-a3b",
        "ple": "q4",
        "vision": "off",
        "effort": "low",
        "context": "32k",
        "parallel": 2,
        "extra_params": {
          "--cache-dir": "C:\\Program Data\\strata cache",
          "--threads": "8"
        }
      }
    }
  },
  {
    "model_id": "bool-model",
    "base_ctx": 4096,
    "file_name": null,
    "params": {},
    "engines": {
      "strata": {
        "strata_model_id": "bool-balanced",
        "preset": "",
        "model": "balanced",
        "family": "qwen4-35b-a3b",
        "ple": "q4",
        "vision": "off",
        "effort": "low",
        "context": "16k",
        "parallel": 1,
        "extra_params": {
          "--flash": true,
          "--threads": "4"
        }
      }
    }
  }
]
JSON

write_conf() {
    local os_type="${1:-linux}"
    cat > "$FIXTURE/engine.conf" <<CONF
OS_TYPE="$os_type"
WSL_NAT="false"
WIN_DIR="/mnt/c/Windows"
BASE_DIR="$FIXTURE/engines"
MODELS_ROOT="$FIXTURE/models"
VALID_ENGINES="ollama llama dummy strata"
DEFAULT_USERS="1"
DEFAULT_TTL="30m"
DEFAULT_KV_CACHE="q8_0"
DEFAULT_FLASH_ATTN="true"
DEFAULT_THINKING="off"
DEFAULT_TOOLS="false"
DEFAULT_GPU_LAYERS="99"
STRATA_ENABLED="true"
STRATA_BIND="0.0.0.0"
STRATA_PORT="8082"
STRATA_HEALTH_CHECK="strata"
STRATA_DIR="$FIXTURE/engines/Strata"
STRATA_MODELS_DIR="$FIXTURE/models/Strata"
STRATA_DEFAULT_PRESET=""
STRATA_START_ATTEMPTS="45"
STRATA_START_SLEEP="0"
LOG_DIR="./logs"
EXIT_SUCCESS=0
EXIT_ERROR=1
EXIT_NOT_FOUND=2
EXIT_ALREADY_RUNNING=3
EXIT_NOT_RUNNING=4
CONF
}

write_conf

# ── Mocks for the action-script tests (curl / powershell.exe / wslpath) ──────

# Mock curl: serves /health, /v1/models and /unload; records every call as
# "METHOD URL PAYLOAD" and reports the server as down (empty output, exit 7)
# while the up-flag file is absent.
cat > "$FIXTURE/bin/curl" <<'MOCK'
#!/bin/bash
method="GET"; url=""; payload=""; prev=""
for arg in "$@"; do
    case "$prev" in
        -X) method="$arg" ;;
        -d) payload="$arg" ;;
    esac
    case "$arg" in
        http://*) url="$arg" ;;
    esac
    prev="$arg"
done
printf '%s %s %s\n' "$method" "$url" "$payload" >> "$STRATA_TEST_CALL_LOG"
if [ ! -e "$STRATA_TEST_UP_FILE" ]; then
    exit 7
fi
case "$url" in
    */health)    printf '{"status":"ok","service":"strata","loaded":true,"model":"qwen4-35b-a3b-balanced"}\n' ;;
    */v1/models) printf '{"data":[{"id":"qwen4-35b-a3b-balanced","object":"model","status":{"value":"loaded"}}]}\n' ;;
    */unload)    printf '{"status":"ok"}\n' ;;
    *)           printf '{}\n' ;;
esac
exit 0
MOCK

# Mock powershell.exe: records argv one-per-line; a start invocation raises the
# up-flag (server becomes healthy), a stop invocation drops it.
cat > "$FIXTURE/bin/powershell.exe" <<'MOCK'
#!/bin/bash
printf '%s\n' "$@" > "${STRATA_TEST_PS_CAPTURE:-/dev/null}"
for arg in "$@"; do
    case "$arg" in
        *strata-start-win*) touch "$STRATA_TEST_UP_FILE" ;;
        *strata-stop-win*)  rm -f "$STRATA_TEST_UP_FILE" ;;
    esac
done
exit 0
MOCK

# Mock wslpath: `wslpath -w <path>` -> a stable Windows-style path
cat > "$FIXTURE/bin/wslpath" <<'MOCK'
#!/bin/bash
printf 'C:\\WindowsPath\\%s\n' "$(basename "$2")"
MOCK

chmod +x "$FIXTURE/bin/"*

export STRATA_TEST_CALL_LOG="$FIXTURE/curl_calls.log"
export STRATA_TEST_UP_FILE="$FIXTURE/strata_up.flag"
export STRATA_TEST_PS_CAPTURE="$FIXTURE/ps_args.txt"
export PATH="$FIXTURE/bin:$PATH"

wait_for_file() {
    local f="$1" i=0
    while [ ! -s "$f" ] && [ $i -lt 40 ]; do
        sleep 0.05
        i=$((i + 1))
    done
    [ -s "$f" ]
}

# Value of the argument following $1 in the captured powershell.exe argv
ps_value() {
    awk -v key="$1" '$0 == key {getline v; print v; exit}' "$STRATA_TEST_PS_CAPTURE"
}

# Run a strata-api.sh function in a subshell with the fixture loaded.
# Usage: strata_fn "<shell snippet>"  (stdout captured, stderr discarded)
strata_fn() {
    bash -c "
        source '$FIXTURE/strata/strata-api.sh' 2>/dev/null
        $1
    "
}

# ── Test 1: resolved pack args for qwen4-35b-a3b (defaults) ──────────────────
out=$(strata_fn "strata_resolve_pack_args 'qwen4-35b-a3b'")
jq -e '
    .preset == "" and
    .model == "balanced" and
    .family == "qwen4-35b-a3b" and
    .ple == "q4" and
    .vision == "off" and
    .effort == "low" and
    .context == "64k" and
    .parallel == 1 and
    .extra_params == {} and
    .strata_model_id == "qwen4-35b-a3b-balanced"
' <<< "$out" >/dev/null
printf 'PASS strata: resolve_pack_args defaults (qwen4-35b-a3b)\n'

# ── Test 2: CLI users override → parallel (D5) ───────────────────────────────
out=$(strata_fn "strata_resolve_pack_args 'qwen4-35b-a3b' 4")
[ "$(jq -r '.parallel' <<< "$out")" = "4" ]
printf 'PASS strata: resolve_pack_args users override -> parallel=4\n'

# ── Test 3: extra_params preserved as object (with spaced value) ─────────────
out=$(strata_fn "strata_resolve_pack_args 'extra-model'")
jq -e '
    .context == "32k" and
    .parallel == 1 and
    .extra_params == {"--cache-dir": "C:\\Program Data\\strata cache", "--threads": "8"}
' <<< "$out" >/dev/null
printf 'PASS strata: resolve_pack_args extra_params merge + context from engines.strata\n'

# ── Test 4: unknown model → EXIT_NOT_FOUND (2) ───────────────────────────────
rc=0
strata_fn "strata_resolve_pack_args 'does-not-exist'" >/dev/null 2>&1 || rc=$?
[ "$rc" = "2" ]
printf 'PASS strata: unknown model -> exit 2 (EXIT_NOT_FOUND)\n'

# ── Test 5: model without engines.strata block → EXIT_NOT_FOUND (2) ──────────
rc=0
strata_fn "strata_resolve_pack_args 'nostrata-model'" >/dev/null 2>&1 || rc=$?
[ "$rc" = "2" ]
printf 'PASS strata: missing engines.strata block -> exit 2 (EXIT_NOT_FOUND)\n'

# ── Test 6: invalid cli_users → EXIT_ERROR (1) ───────────────────────────────
rc=0
strata_fn "strata_resolve_pack_args 'qwen4-35b-a3b' 'abc'" >/dev/null 2>&1 || rc=$?
[ "$rc" = "1" ]
printf 'PASS strata: invalid users -> exit 1 (EXIT_ERROR)\n'

# ── Test 7: library loads cleanly and exposes the §3.1 API surface ───────────
out=$(strata_fn "declare -F strata_api_call strata_running strata_health strata_list_models strata_running_models strata_unload strata_resolve_pack_args strata_start_pack strata_wait_ready strata_stop | wc -l")
[ "$out" = "10" ]
printf 'PASS strata: library defines all 10 §3.1 functions\n'

# ── Test 8 (a): WSL start.sh -> expected powershell.exe argv + JSON envelope ─
write_conf "wsl"
rm -f "$STRATA_TEST_UP_FILE" "$STRATA_TEST_PS_CAPTURE" "$STRATA_TEST_CALL_LOG"

rc=0
out=$(bash "$FIXTURE/strata/start.sh" "bool-model" 2>"$FIXTURE/stderr8.txt") || rc=$?
[ "$rc" = "0" ]
wait_for_file "$STRATA_TEST_PS_CAPTURE"
# jq -s 'length == 1' proves stdout contains exactly ONE JSON document
jq -se '
    length == 1 and
    .[0].status == "success" and .[0].action == "start" and .[0].engine == "strata" and
    .[0].data.state == "running"
' <<< "$out" >/dev/null
grep -qx -- '-NoTui' "$STRATA_TEST_PS_CAPTURE"
[ "$(ps_value -Port)" = "8082" ]
[ "$(ps_value -Parallel)" = "1" ]
[ "$(ps_value -Family)" = "qwen4-35b-a3b" ]
[ "$(ps_value -Context)" = "16k" ]
[ "$(ps_value -Access)" = "lan" ]
[ "$(ps_value -ExtraParams)" = "--flash --threads 4" ]
printf 'PASS strata: WSL start.sh powershell.exe argv + single JSON envelope\n'

# ── Test 9 (b): start.sh already running -> exit 3 + JSON ────────────────────
write_conf "wsl"
rm -f "$STRATA_TEST_PS_CAPTURE"
touch "$STRATA_TEST_UP_FILE"

rc=0
out=$(bash "$FIXTURE/strata/start.sh" "bool-model" 2>/dev/null) || rc=$?
[ "$rc" = "3" ]
jq -se '
    length == 1 and
    .[0].status == "error" and .[0].action == "start" and
    .[0].data.state == "already_running"
' <<< "$out" >/dev/null
[ ! -e "$STRATA_TEST_PS_CAPTURE" ]
printf 'PASS strata: start.sh already running -> exit 3 + JSON\n'

# ── Test 10 (c): status.sh running and stopped ───────────────────────────────
write_conf "linux"
touch "$STRATA_TEST_UP_FILE"

out=$(bash "$FIXTURE/strata/status.sh" 2>/dev/null)
jq -se '
    length == 1 and
    .[0].status == "success" and .[0].action == "status" and .[0].engine == "strata" and
    .[0].data.state == "running" and
    .[0].data.port_status == "listening" and
    .[0].data.port == 8082 and
    .[0].data.health.service == "strata" and
    .[0].data.models_loaded == ["qwen4-35b-a3b-balanced"] and
    .[0].data.models_running == ["qwen4-35b-a3b-balanced"]
' <<< "$out" >/dev/null

rm -f "$STRATA_TEST_UP_FILE"
rc=0
out=$(bash "$FIXTURE/strata/status.sh" 2>/dev/null) || rc=$?
[ "$rc" = "0" ]
jq -se '
    length == 1 and
    .[0].status == "success" and .[0].action == "status" and
    .[0].data.state == "stopped" and
    .[0].data.port_status == "not_listening" and
    .[0].data.models_loaded == [] and
    .[0].data.models_running == []
' <<< "$out" >/dev/null
printf 'PASS strata: status.sh running + stopped (not_listening, exit 0)\n'

# ── Test 11 (d): stop.sh stopped -> exit 4; running -> stop-win.ps1 + exit 0 ─
write_conf "wsl"
rm -f "$STRATA_TEST_UP_FILE" "$STRATA_TEST_PS_CAPTURE" "$STRATA_TEST_CALL_LOG"

rc=0
out=$(bash "$FIXTURE/strata/stop.sh" 2>/dev/null) || rc=$?
[ "$rc" = "4" ]
jq -se '
    length == 1 and
    .[0].status == "success" and .[0].action == "stop" and
    .[0].data.state == "stopped"
' <<< "$out" >/dev/null

touch "$STRATA_TEST_UP_FILE"
rc=0
out=$(bash "$FIXTURE/strata/stop.sh" 2>/dev/null) || rc=$?
[ "$rc" = "0" ]
jq -se '
    length == 1 and
    .[0].status == "success" and .[0].action == "stop" and
    .[0].data.state == "stopped"
' <<< "$out" >/dev/null
grep -q 'strata-stop-win.ps1' "$STRATA_TEST_PS_CAPTURE"
[ "$(ps_value -Port)" = "8082" ]
printf 'PASS strata: stop.sh stopped -> exit 4; running -> strata-stop-win.ps1 + exit 0\n'

# ── Test 12 (e): show.sh /v1/models info; unload.sh POSTs /unload ────────────
write_conf "linux"
touch "$STRATA_TEST_UP_FILE"
rm -f "$STRATA_TEST_CALL_LOG"

out=$(bash "$FIXTURE/strata/show.sh" "bool-model" 2>/dev/null)
jq -se '
    length == 1 and
    .[0].status == "success" and .[0].action == "show" and
    .[0].data.model == "bool-model" and
    .[0].data.info.id == "qwen4-35b-a3b-balanced"
' <<< "$out" >/dev/null

rc=0
out=$(bash "$FIXTURE/strata/unload.sh" "bool-model" 2>/dev/null) || rc=$?
[ "$rc" = "0" ]
jq -se '
    length == 1 and
    .[0].status == "success" and .[0].action == "unload" and
    .[0].data.status == "unloaded"
' <<< "$out" >/dev/null
grep -Fxq 'POST http://localhost:8082/unload {"model":"bool-model"}' "$STRATA_TEST_CALL_LOG"
printf 'PASS strata: show.sh /v1/models info + unload.sh POST /unload -> exit 0\n'

# ── Test 13 (f): OS_TYPE=linux without strata binary -> exit 2 + JSON ────────
write_conf "linux"
rm -f "$STRATA_TEST_UP_FILE"

rc=0
out=$(bash "$FIXTURE/strata/start.sh" "qwen4-35b-a3b" 2>"$FIXTURE/stderr13.txt") || rc=$?
[ "$rc" = "2" ]
jq -se '
    length == 1 and
    .[0].status == "error" and .[0].action == "start" and .[0].engine == "strata"
' <<< "$out" >/dev/null
grep -q "strata binary not found" "$FIXTURE/stderr13.txt" || grep -q "not implemented" "$FIXTURE/stderr13.txt"
printf 'PASS strata: linux without strata binary -> exit 2 + JSON\n'

printf '\nAll strata-api.sh tests passed.\n'