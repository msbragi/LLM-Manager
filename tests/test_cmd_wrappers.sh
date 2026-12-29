#!/usr/bin/env bash
# Hermetic tests for engine command wrappers and Strata pack helpers.
# Repository scripts are copied into a temporary fixture; configuration,
# binaries, captures, and logs stay below that fixture.

set -uo pipefail

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_BASE="${TMPDIR:-/tmp/opencode}"
mkdir -p "$TMP_BASE" || fail "cannot create temp base $TMP_BASE"
TMP_DIR="$(mktemp -d "$TMP_BASE/cmd-wrappers.XXXXXX")" || fail "mktemp failed"
trap 'rm -rf "$TMP_DIR"' EXIT

FIXTURE="$TMP_DIR/repo"
MOCK_BIN="$TMP_DIR/mock-bin"
mkdir -p "$FIXTURE/strata" "$FIXTURE/ollama" "$FIXTURE/llama" "$MOCK_BIN" \
    || fail "cannot create fixture directories"

cp "$ROOT/engine-run.sh" "$FIXTURE/engine-run.sh" || fail "cannot copy engine-run.sh"
cp "$ROOT/strata/strata-cmd.sh" "$FIXTURE/strata/strata-cmd.sh" || fail "cannot copy strata-cmd.sh"
cp "$ROOT/ollama/ollama-cmd.sh" "$FIXTURE/ollama/ollama-cmd.sh" || fail "cannot copy ollama-cmd.sh"
cp "$ROOT/llama/llama-cmd.sh" "$FIXTURE/llama/llama-cmd.sh" || fail "cannot copy llama-cmd.sh"
cp "$ROOT/strata/strata-api.sh" "$FIXTURE/strata/strata-api.sh" || fail "cannot copy strata-api.sh"
: > "$FIXTURE/strata/strata-cmd-win.ps1" || fail "cannot create PowerShell fixture"

# Configuration and model doubles avoid depending on the real engine.conf.
cat > "$FIXTURE/engine-common.sh" <<'EOF'
#!/bin/bash
EXIT_SUCCESS=0
EXIT_ERROR=1
EXIT_NOT_FOUND=2
EXIT_ALREADY_RUNNING=3
EXIT_NOT_RUNNING=4
VALID_COMMANDS="cmd start stop status load unload show config models"
VALID_ENGINES="ollama llama strata dummy"

load_config() {
    OS_TYPE="${MOCK_OS_TYPE:-linux}"
    STRATA_DIR="${MOCK_STRATA_DIR:-/tmp/strata data}"
    OLLAMA_BIND="${MOCK_OLLAMA_BIND:-0.0.0.0}"
    OLLAMA_PORT="${MOCK_OLLAMA_PORT:-11434}"
    MODELS_ROOT="${MOCK_MODELS_ROOT:-/tmp/models root}"
    BASE_DIR="${MOCK_BASE_DIR:-/tmp/base}"
    STRATA_PORT="${MOCK_STRATA_PORT:-8080}"
    STRATA_MODELS_DIR="${MOCK_STRATA_MODELS_DIR:-/tmp/models root}"
    STRATA_BIND="${MOCK_STRATA_BIND:-0.0.0.0}"
    LOG_DIR="logs"
}

find_binary() {
    command -v "$1" 2>/dev/null
}

get_api_host() {
    printf '%s\n' '127.0.0.1'
}

json_output() {
    jq -cn --arg status "$1" --arg action "$2" --arg engine "$3" \
        --argjson data "$4" '{status:$status,action:$action,engine:$engine,data:$data}'
}

resolve_model_params() {
    local model_id="$1"
    local cli_users="${3:-}"
    local users="${cli_users:-1}"
    case "$model_id" in
        nemochonk-nano-95b|qwen4-35b-a3b)
            jq -cn --arg model_id "$model_id" --argjson users "$users" \
                '{model_id:$model_id,users:$users}'
            ;;
        *)
            return "$EXIT_NOT_FOUND"
            ;;
    esac
}

get_model_config() {
    case "$1" in
        nemochonk-nano-95b)
            jq -cn '{
                engines: {strata: {
                    preset: "", model: "nemochonk-nano-95b", family: "",
                    ple: "", vision: "", effort: "", context: "64k",
                    parallel: 1, extra_params: {},
                    strata_model_id: "nemochonk-nano-95b"
                }}
            }'
            ;;
        qwen4-35b-a3b)
            jq -cn '{
                engines: {strata: {
                    preset: "", model: "qwen4-35b-a3b", family: "",
                    ple: "q4", vision: "", effort: "low", context: "64k",
                    parallel: 1, extra_params: {},
                    strata_model_id: "qwen4-35b-a3b"
                }}
            }'
            ;;
        *)
            return "$EXIT_NOT_FOUND"
            ;;
    esac
}
EOF

cat > "$MOCK_BIN/powershell.exe" <<'EOF'
#!/bin/bash
if [ -z "${MOCK_CAPTURE:-}" ]; then
    exit 1
fi
: > "$MOCK_CAPTURE"
for arg in "$@"; do
    printf '%s\0' "$arg" >> "$MOCK_CAPTURE"
done
exit "${MOCK_EXIT_CODE:-0}"
EOF

cat > "$MOCK_BIN/wslpath" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-w" ]; then
    printf 'win:%s\n' "$2"
else
    printf 'win:%s\n' "${1:-}"
fi
EOF

cat > "$MOCK_BIN/tool-mock" <<'EOF'
#!/bin/bash
if [ -z "${MOCK_CAPTURE:-}" ]; then
    exit 1
fi
printf '%s' "${0##*/}" > "${MOCK_CAPTURE}.tool"
printf '%s' "${OLLAMA_HOST:-}" > "${MOCK_CAPTURE}.host"
: > "$MOCK_CAPTURE"
for arg in "$@"; do
    printf '%s\0' "$arg" >> "$MOCK_CAPTURE"
done
exit "${MOCK_EXIT_CODE:-0}"
EOF

for tool in ollama llama-server llama-bench; do
    cp "$MOCK_BIN/tool-mock" "$MOCK_BIN/$tool" || fail "cannot create mock $tool"
done
chmod +x "$MOCK_BIN/powershell.exe" "$MOCK_BIN/wslpath" \
    "$MOCK_BIN/ollama" "$MOCK_BIN/llama-server" "$MOCK_BIN/llama-bench" \
    || fail "cannot make mock binaries executable"

RUN_STATUS=0
run_capture() {
    local out="$1" err="$2"
    shift 2
    "$@" >"$out" 2>"$err"
    RUN_STATUS=$?
}

assert_json_error() {
    local file="$1"
    jq -e -s 'length == 1 and .[0].status == "error"' "$file" >/dev/null \
        || fail "invalid JSON error envelope in $file"
}

assert_args() {
    local file="$1"
    shift
    local expected=("$@")
    local actual=()
    mapfile -d '' -t actual < "$file" || fail "cannot read captured args"
    if [ "${#actual[@]}" -ne "${#expected[@]}" ]; then
        fail "argument count mismatch in $file"
    fi
    local i
    for ((i=0; i<${#expected[@]}; i++)); do
        if [ "${actual[$i]}" != "${expected[$i]}" ]; then
            fail "argument $i mismatch in $file"
        fi
    done
}

assert_no_flag() {
    local file="$1" flag="$2"
    local actual=()
    mapfile -d '' -t actual < "$file" || fail "cannot read captured args"
    local arg
    for arg in "${actual[@]}"; do
        if [ "$arg" = "$flag" ]; then
            fail "$flag unexpectedly present in $file"
        fi
    done
}

assert_flag_pair() {
    local file="$1" flag="$2" value="$3"
    local actual=()
    mapfile -d '' -t actual < "$file" || fail "cannot read captured args"
    local found=0 i
    for ((i=0; i<${#actual[@]}-1; i++)); do
        if [ "${actual[$i]}" = "$flag" ]; then
            if [ "${actual[$i+1]}" != "$value" ]; then
                fail "$flag has wrong value in $file"
            fi
            found=1
        fi
    done
    if [ "$found" -ne 1 ]; then
        fail "$flag $value missing from $file"
    fi
}

TEST_COUNT=0
pass() {
    TEST_COUNT=$((TEST_COUNT + 1))
    printf 'ok %d - %s\n' "$TEST_COUNT" "$1"
}

# 1. engine-run.sh command error handling.
run_capture "$TMP_DIR/engine-missing.out" "$TMP_DIR/engine-missing.err" \
    env MOCK_OS_TYPE=linux bash "$FIXTURE/engine-run.sh" cmd
[ "$RUN_STATUS" -eq 1 ] || fail "missing engine should exit 1, got $RUN_STATUS"
assert_json_error "$TMP_DIR/engine-missing.out"
pass "engine-run missing engine"

run_capture "$TMP_DIR/engine-invalid.out" "$TMP_DIR/engine-invalid.err" \
    env MOCK_OS_TYPE=linux bash "$FIXTURE/engine-run.sh" cmd not-an-engine
[ "$RUN_STATUS" -eq 1 ] || fail "invalid engine should exit 1, got $RUN_STATUS"
assert_json_error "$TMP_DIR/engine-invalid.out"
pass "engine-run invalid engine"

run_capture "$TMP_DIR/engine-dummy.out" "$TMP_DIR/engine-dummy.err" \
    env MOCK_OS_TYPE=linux bash "$FIXTURE/engine-run.sh" cmd dummy
[ "$RUN_STATUS" -eq 2 ] || fail "missing dummy script should exit 2, got $RUN_STATUS"
assert_json_error "$TMP_DIR/engine-dummy.out"
pass "engine-run missing script"

# 2. WSL Strata argument passthrough, including whitespace and exit status.
STRATA_CAP="$TMP_DIR/strata-cmd.args"
MOCK_PATH="$MOCK_BIN:${PATH:-}"
run_capture "$TMP_DIR/strata-cmd.out" "$TMP_DIR/strata-cmd.err" \
    env MOCK_OS_TYPE=wsl MOCK_STRATA_DIR="$TMP_DIR/strata data" \
    MOCK_CAPTURE="$STRATA_CAP" MOCK_EXIT_CODE=42 PATH="$MOCK_PATH" \
    bash "$FIXTURE/strata/strata-cmd.sh" "model with spaces" --help -Verbose
[ "$RUN_STATUS" -eq 42 ] || fail "Strata wrapper should propagate 42, got $RUN_STATUS"
assert_args "$STRATA_CAP" \
    -NoLogo -NoProfile -ExecutionPolicy Bypass \
    -File "win:$FIXTURE/strata/strata-cmd-win.ps1" \
    "win:$TMP_DIR/strata data" \
    "model with spaces" --help -Verbose
pass "strata-cmd WSL argument and exit-code passthrough"

# 3. Ollama bind mapping and explicit bind preservation.
OLLAMA_CAP="$TMP_DIR/ollama-default.args"
run_capture "$TMP_DIR/ollama-default.out" "$TMP_DIR/ollama-default.err" \
    env MOCK_OS_TYPE=linux MOCK_OLLAMA_BIND=0.0.0.0 MOCK_OLLAMA_PORT=11434 \
    MOCK_MODELS_ROOT="$TMP_DIR/models root" MOCK_CAPTURE="$OLLAMA_CAP" \
    PATH="$MOCK_PATH" bash "$FIXTURE/ollama/ollama-cmd.sh" list
[ "$RUN_STATUS" -eq 0 ] || fail "Ollama default bind wrapper failed: $RUN_STATUS"
host="$(cat "${OLLAMA_CAP}.host")" || fail "cannot read Ollama host capture"
[ "$host" = "127.0.0.1:11434" ] || fail "0.0.0.0 was not mapped to loopback"
assert_args "$OLLAMA_CAP" list
pass "ollama-cmd wildcard bind mapping"

OLLAMA_CAP="$TMP_DIR/ollama-explicit.args"
run_capture "$TMP_DIR/ollama-explicit.out" "$TMP_DIR/ollama-explicit.err" \
    env MOCK_OS_TYPE=linux MOCK_OLLAMA_BIND=192.0.2.25 MOCK_OLLAMA_PORT=9999 \
    MOCK_MODELS_ROOT="$TMP_DIR/models root" MOCK_CAPTURE="$OLLAMA_CAP" \
    PATH="$MOCK_PATH" bash "$FIXTURE/ollama/ollama-cmd.sh" show "model with spaces"
[ "$RUN_STATUS" -eq 0 ] || fail "Ollama explicit bind wrapper failed: $RUN_STATUS"
host="$(cat "${OLLAMA_CAP}.host")" || fail "cannot read Ollama host capture"
[ "$host" = "192.0.2.25:9999" ] || fail "explicit Ollama bind was not preserved"
assert_args "$OLLAMA_CAP" show "model with spaces"
pass "ollama-cmd explicit bind preservation"

# 4. llama.cpp tool selection and missing-tool handling.
LLAMA_CAP="$TMP_DIR/llama-default.args"
run_capture "$TMP_DIR/llama-default.out" "$TMP_DIR/llama-default.err" \
    env MOCK_OS_TYPE=linux MOCK_CAPTURE="$LLAMA_CAP" PATH="$MOCK_PATH" \
    bash "$FIXTURE/llama/llama-cmd.sh" --help "arg with spaces"
[ "$RUN_STATUS" -eq 0 ] || fail "llama default tool wrapper failed: $RUN_STATUS"
tool="$(cat "${LLAMA_CAP}.tool")" || fail "cannot read llama tool capture"
[ "$tool" = "llama-server" ] || fail "dash-first argument did not select llama-server"
assert_args "$LLAMA_CAP" --help "arg with spaces"
pass "llama-cmd default llama-server"

LLAMA_CAP="$TMP_DIR/llama-bench.args"
run_capture "$TMP_DIR/llama-bench.out" "$TMP_DIR/llama-bench.err" \
    env MOCK_OS_TYPE=linux MOCK_CAPTURE="$LLAMA_CAP" PATH="$MOCK_PATH" \
    bash "$FIXTURE/llama/llama-cmd.sh" llama-bench --help
[ "$RUN_STATUS" -eq 0 ] || fail "llama explicit tool wrapper failed: $RUN_STATUS"
tool="$(cat "${LLAMA_CAP}.tool")" || fail "cannot read llama tool capture"
[ "$tool" = "llama-bench" ] || fail "explicit llama-bench was not selected"
assert_args "$LLAMA_CAP" --help
pass "llama-cmd explicit llama-bench"

run_capture "$TMP_DIR/llama-missing.out" "$TMP_DIR/llama-missing.err" \
    env MOCK_OS_TYPE=linux PATH="$MOCK_PATH" \
    bash "$FIXTURE/llama/llama-cmd.sh" llama-not-real
[ "$RUN_STATUS" -eq 2 ] || fail "missing llama tool should exit 2, got $RUN_STATUS"
pass "llama-cmd missing tool"

# 5. Strata pack argument resolution, including CLI users precedence.
NEMO_RESOLVE="$TMP_DIR/nemo-resolve.json"
run_capture "$NEMO_RESOLVE" "$TMP_DIR/nemo-resolve.err" \
    env MOCK_OS_TYPE=linux bash -c \
    'source "$1/strata/strata-api.sh"; strata_resolve_pack_args "$2" "$3"' \
    _ "$FIXTURE" nemochonk-nano-95b 2
[ "$RUN_STATUS" -eq 0 ] || fail "nemochonk pack resolution failed: $RUN_STATUS"
jq -e '.ple == "" and .effort == "" and .parallel == 2' "$NEMO_RESOLVE" >/dev/null \
    || fail "nemochonk resolved ple/effort/users are incorrect"
pass "strata_resolve_pack_args nemochonk CLI users"

QWEN_RESOLVE="$TMP_DIR/qwen-resolve.json"
run_capture "$QWEN_RESOLVE" "$TMP_DIR/qwen-resolve.err" \
    env MOCK_OS_TYPE=linux bash -c \
    'source "$1/strata/strata-api.sh"; strata_resolve_pack_args "$2" "$3"' \
    _ "$FIXTURE" qwen4-35b-a3b ""
[ "$RUN_STATUS" -eq 0 ] || fail "qwen pack resolution failed: $RUN_STATUS"
jq -e '.ple == "q4" and .effort == "low"' "$QWEN_RESOLVE" >/dev/null \
    || fail "qwen resolved ple/effort are incorrect"
pass "strata_resolve_pack_args qwen ple and effort"

# 6. Strata launch flags for the two pack configurations.
NEMO_START_CAP="$TMP_DIR/nemo-start.args"
run_capture "$TMP_DIR/nemo-start.out" "$TMP_DIR/nemo-start.err" \
    env MOCK_OS_TYPE=wsl MOCK_STRATA_DIR="$TMP_DIR/strata data" \
    MOCK_STRATA_MODELS_DIR="$TMP_DIR/models data" MOCK_STRATA_PORT=8080 \
    MOCK_STRATA_BIND=0.0.0.0 MOCK_CAPTURE="$NEMO_START_CAP" \
    RESOLVED="$(cat "$NEMO_RESOLVE")" PATH="$MOCK_PATH" \
    bash -c 'source "$1/strata/strata-api.sh"; strata_start_pack "$RESOLVED"; wait' \
    _ "$FIXTURE"
[ "$RUN_STATUS" -eq 0 ] || fail "nemochonk pack launch failed: $RUN_STATUS"
assert_no_flag "$NEMO_START_CAP" -Ple
assert_no_flag "$NEMO_START_CAP" -Effort
pass "strata_start_pack omits empty nemochonk ple/effort"

QWEN_START_CAP="$TMP_DIR/qwen-start.args"
run_capture "$TMP_DIR/qwen-start.out" "$TMP_DIR/qwen-start.err" \
    env MOCK_OS_TYPE=wsl MOCK_STRATA_DIR="$TMP_DIR/strata data" \
    MOCK_STRATA_MODELS_DIR="$TMP_DIR/models data" MOCK_STRATA_PORT=8080 \
    MOCK_STRATA_BIND=0.0.0.0 MOCK_CAPTURE="$QWEN_START_CAP" \
    RESOLVED="$(cat "$QWEN_RESOLVE")" PATH="$MOCK_PATH" \
    bash -c 'source "$1/strata/strata-api.sh"; strata_start_pack "$RESOLVED"; wait' \
    _ "$FIXTURE"
[ "$RUN_STATUS" -eq 0 ] || fail "qwen pack launch failed: $RUN_STATUS"
assert_flag_pair "$QWEN_START_CAP" -Ple q4
assert_flag_pair "$QWEN_START_CAP" -Effort low
pass "strata_start_pack includes qwen ple/effort"

printf 'All %d tests passed\n' "$TEST_COUNT"
exit 0

