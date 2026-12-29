# AGENTS.md — `llm-manager`

Concise rules for coding agents working in this repository.

## 1. Execution Discipline (IMPORTANT)
- **Strict scope:** Read **only** the files explicitly named in the task (plus at most one reference script if needed). Do **not** scan, grep, or re-read the whole codebase.
- **Minimal reasoning:** Keep internal reasoning ultra-brief (a few sentences max); begin editing and verifying immediately rather than drafting entire files inside reasoning tokens.
- **No full-doc rereads:** When asked to execute a specific Phase from a plan (e.g. `docs/strata-integration-plan.md`), read **only** that Phase and its referenced section — not the entire document.
- **Iterative targeted verification:** After creating/editing the requested files, run **only** the targeted verification command(s) for the current step (e.g. `bash -n <file>` and the 1–2 commands for that step). Do **not** stop on the first error: fix and re-run until verification exits `0` (max 3 attempts on the same error; never weaken or skip tests to force a pass). Do **not** run full regression suites or explore unrelated scripts unless explicitly asked.
- **Pre-exit self-review & `git status` check:** Before finishing, do a brief self-review of your changes and run `git status --short` to confirm **zero out-of-scope or legacy files** were modified.
- **Compact report & STOP:** As soon as verification exits `0` (or after 3 failed attempts on the same error), output **only** this compact report and **STOP** immediately:
  ```text
  RESULT: OK | BLOCKED
  FILES: <comma-separated list of created/modified files>
  VERIFY: <command> -> exit <code> (<brief pass/fail count>)
  NOTES: <optional 1-2 lines: edge cases, assumptions, or blocker details; "none" if clean>
  ```

## 2. Repository Contract
- **Dual Output Contract:**
  - `stdout`: **strictly valid JSON** emitted via `json_output "<status>" "<action>" "<engine>" "<json_data>"`. Never print plain text to `stdout`.
  - `stderr`: all logs and debug output via `log_msg "<INFO|WARN|ERROR|SUCCESS>" "<msg>"` (or `>&2`).
- **Exit codes** (defined in `engine.conf`):
  - `0` = `EXIT_SUCCESS`
  - `1` = `EXIT_ERROR`
  - `2` = `EXIT_NOT_FOUND`
  - `3` = `EXIT_ALREADY_RUNNING`
  - `4` = `EXIT_NOT_RUNNING`
- **Engine layout:** Each engine lives in `<engine>/` (`ollama/`, `llama/`, `strata/`) with `<engine>-api.sh` and action scripts (`start.sh`, `stop.sh`, `status.sh`, `load.sh`, `unload.sh`, `show.sh`). Every action script sources `<engine>-api.sh` (which sources `../engine-common.sh`, calls `load_config`, and resolves `API_HOST=$(get_api_host) || exit "$EXIT_ERROR"`).
- **JSON construction:** Always build dynamic JSON payloads with `jq -cn --arg ...` / `--argjson ...` rather than raw string interpolation.
- **Status contract:** `status.sh` must always emit a single valid JSON envelope on `stdout` and exit `0` even when stopped (`"state":"stopped"`, `"port_status":"not_listening"`, `"models_loaded":[]`, `"models_running":[]`).
- **Logs path:** Always write engine logs to `"$SCRIPT_DIR/../$LOG_DIR/<engine>.log"` after `mkdir -p "$SCRIPT_DIR/../$LOG_DIR"`.
- **Executables:** Always `chmod +x` any newly created `.sh` script.
