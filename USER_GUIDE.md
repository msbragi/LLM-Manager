# LLM Manager — User Guide

Practical end-user manual for managing local LLM engines (`ollama`, `llama`, `strata`), downloading models from Hugging Face, and keeping disk space clean and aligned with your configuration.

> For deep flag-level documentation of any utility, run it with `--help` (for example `./engine-hf.sh --help` or `./engine-storage.sh --help`).

---

## 1. Quick Command Map

| What you want to do | Script to use | Example |
|---|---|---|
| Check system/engine status, start/stop engines, load/unload models | `./engine-run.sh` | `./engine-run.sh status` |
| List models configured in your dictionary | `./engine-run.sh models` | `./engine-run.sh models -h` |
| Search and download models from Hugging Face | `./engine-hf.sh` | `./engine-hf.sh download SC117/... -f UD-Q4_K_M --dry-run` |
| Inspect disk usage, orphans, empty dirs, and safely delete models | `./engine-storage.sh` | `./engine-storage.sh scan` |

---

## 2. Core Configuration Files

Two files are the heart of `llm-manager`. Configure them carefully before running engines:

### 2.1 `engine.conf` — System & Engine Settings

`engine.conf` defines your environment, directories, ports, and global runtime defaults.

Key settings to review on first setup:

- **Environment & Networking**
  - `OS_TYPE`: `"wsl"` (engines run on Windows host, managed from WSL2) or `"linux"` (native Linux / inside WSL2).
  - `WSL_NAT`: `""` (auto-detect via `wslinfo`), `"true"` (NAT), or `"false"` (mirrored networking).
- **Directories**
  - `BASE_DIR`: Root folder containing your engine binaries and model storage.
  - `MODELS_ROOT`: Base directory for downloaded GGUF models and managed repositories (defaults to `"$BASE_DIR/Models"`).
  - `STRATA_DIR` / `STRATA_MODELS_DIR`: Strata runtime and pack storage paths.
  - `LOG_DIR`: Where engine logs are written (default `"./logs"`).
- **Engine Enablement & Ports**
  - `VALID_ENGINES`: Whitelist of supported engines (`ollama llama dummy strata`).
  - `MULTI_ENGINE_ENABLED`: Whether multiple engines may run simultaneously (`"false"` by default).
  - `OLLAMA_ENABLED`, `OLLAMA_PORT`, `OLLAMA_BIND`, `OLLAMA_MAX_LOADED_MODELS`
  - `LLAMA_ENABLED`, `LLAMA_PORT`, `LLAMA_BIND`
  - `STRATA_ENABLED`, `STRATA_PORT`, `STRATA_BIND`, `STRATA_DEFAULT_PRESET`
- **Global Runtime Defaults**
  - `DEFAULT_USERS` (`1`), `DEFAULT_TTL` (`30m`), `DEFAULT_KV_CACHE` (`q8_0`), `DEFAULT_FLASH_ATTN` (`true`), `DEFAULT_THINKING` (`off`), `DEFAULT_TOOLS` (`false`), `DEFAULT_GPU_LAYERS` (`99`).

**Parameter precedence:** `engine.conf` defaults → model-level `params` in `engine-models.json` → engine-specific overrides in `engine-models.json` → CLI arguments (such as `[users]`).

You can inspect the active configuration at any time with:

```bash
./engine-run.sh config
```

---

### 2.2 `engine-models.json` — The Model Dictionary

`engine-models.json` is the catalog of models that `engine-run.sh` knows how to load and that `engine-storage.sh` uses to distinguish **active/registered models** from **orphans** (files on disk not referenced by any entry) and **missing entries** (entries whose GGUF file no longer exists on disk).

Each entry is a JSON object with:

- `model_id`: Short identifier used in CLI commands (e.g. `gemma4-12B`, `qwen4-35b-a3b`).
- `display_name`: Human-readable label.
- `family`: Prompt/template family (e.g. `gemma`, `llama`, `qwen`, `granite`).
- `base_ctx`: Context size per user (`max_ctx = base_ctx * users`).
- `file_name`: Exact `.gguf` filename on disk (for sharded GGUFs, use the first shard `-00001-of-0000N.gguf`; for Strata packs, set `null`).
- `params`: Optional overrides (`thinking`, `tools`, `kv_cache`, `flash_attention`, `ttl`, `gpu_layers`, `mmproj_file`, `users`).
- `engines`: Which engines can run this model and their specific settings:
  - `ollama`: `loader` (`"gguf"` or `"native"`), `ollama_name`, optional `native_tag`, `extra_params`.
  - `llama`: `extra_params` (CLI flags passed to `llama-server`).
  - `strata`: `loader` (`"pack"`), `strata_model_id`, `family`, `model`, `ple`, `vision`, `effort`, `context`, `parallel`, `preset`.

**Example: registering a downloaded GGUF model**

```json
{
  "model_id": "gemma4-12B",
  "display_name": "gemma-4-12B-it-QAT-Q4_0",
  "search_term": "Gemma4-12B",
  "family": "gemma",
  "base_ctx": 8192,
  "file_name": "gemma-4-12B-it-QAT-Q4_0.gguf",
  "params": {
    "thinking": "off",
    "tools": false
  },
  "engines": {
    "ollama": {
      "loader": "gguf",
      "ollama_name": "gemma4-12B",
      "extra_params": {}
    },
    "llama": {
      "extra_params": {
        "-ub": "1024",
        "-b": "2048"
      }
    }
  }
}
```

> Note: `llm-manager` searches `MODELS_ROOT` recursively for `file_name`, so organizing downloads as `$MODELS_ROOT/<provider>/<model>/...` works automatically.

---

## 3. Daily Engine & Model Operations (`engine-run.sh`)

`engine-run.sh` is the main orchestrator. All commands return structured JSON on `stdout` (useful for scripts/UI) and human-readable logs on `stderr`.

### Inspect Configuration, Models & Status

```bash
./engine-run.sh config                    # Show active configuration
./engine-run.sh models -h                 # Formatted table of all registered models
./engine-run.sh models llama -h           # Filter registered models by engine
./engine-run.sh status                    # Full system + all engines status
./engine-run.sh status system             # Host/GPU/memory info only
./engine-run.sh status engines            # All engines status only
./engine-run.sh status ollama             # Single engine status (ollama | llama | strata)
```

### Engine & Model Lifecycle

```bash
./engine-run.sh start <engine> [model_id] [users]    # Start engine (optionally with a model)
./engine-run.sh load <engine> <model_id> [users]     # Load a model into the engine
./engine-run.sh show <engine> [model_id]             # Show loaded model / engine details
./engine-run.sh unload <engine> <model_id>           # Unload a model from memory
./engine-run.sh stop <engine>                        # Stop the engine
./engine-run.sh remove <engine> <model_id>           # Remove a model from an engine
```

- `[users]` scales the effective context window (`base_ctx * users`) for concurrent requests.
- `ollama` supports multiple loaded models (`MULTI_MODEL_ENGINES`); `llama` and `strata` run one active model/pack at a time.

---

## 4. Downloading Models from Hugging Face (`engine-hf.sh`)

`engine-hf.sh` downloads models directly via `curl`/`wget` (no Python or `huggingface-cli` required) and saves them under `$MODELS_ROOT/<provider>/<model>`.

### Recommended Safe Workflow (Especially for Multi-GGUF Repos)

Large GGUF repositories (such as `unsloth/*` or `SC117/*`) often contain dozens of quantizations totaling hundreds of GB. Always inspect and filter before downloading:

1. **Search repositories** (optional):
   ```bash
   ./engine-hf.sh list "Qwen4-35B" 20 table
   ```
2. **Inspect available files and sizes** (recursive, including sharded subdirectories):
   ```bash
   ./engine-hf.sh files SC117/Qwen4-35B-A3B-abliterated-UD-GGUF main -f UD-Q4_K_M -f mmproj
   ```
3. **Preview the download with `--dry-run`**:
   ```bash
   ./engine-hf.sh download SC117/Qwen4-35B-A3B-abliterated-UD-GGUF -f UD-Q4_K_M -f mmproj --dry-run
   ```
4. **Download only the selected files**:
   ```bash
   ./engine-hf.sh download SC117/Qwen4-35B-A3B-abliterated-UD-GGUF -f UD-Q4_K_M -f mmproj
   ```

**Built-in safety:** If a repository contains multiple `.gguf` files and you omit `-f`/`--filter`, `engine-hf.sh` refuses to download everything unless you explicitly pass `--all`.

To scan local model folders against the manifest:

```bash
./engine-hf.sh sync
```

For all flags and formats (`compact`, `json`, custom output directory, branch):

```bash
./engine-hf.sh --help
```

---

## 5. Disk Space & Safe Cleanup (`engine-storage.sh`)

`engine-storage.sh` is the single, safe place to audit disk usage and delete local GGUF models. (`engine-hf.sh delete` intentionally redirects here.)

### 5.1 Audit Disk Usage (`scan` / `status`)

```bash
./engine-storage.sh scan                     # Default: sorted by size (largest first)
./engine-storage.sh scan --orphans           # Show only GGUF models not in engine-models.json
./engine-storage.sh scan --sort provider     # Sort by: size | provider | model | in-use | manifest
./engine-storage.sh scan --json              # Machine-readable JSON output
```

What `scan` shows:
- **Header**: Active `MODELS_ROOT` path plus free/total partition space (`df`).
- **GGUF Models**: Provider, model name, real disk size, whether it is currently loaded (`IN USE`), and whether it is registered in `engine-models.json` (`MANIFEST`). Loose files directly in `MODELS_ROOT` are ignored.
- **Managed Repositories**: Per-model breakdown for **Ollama** (when online; aggregate `blobs+manifests` when offline) and **Strata** (`Strata/models/*`).
- **Missing from Disk**: Entries in `engine-models.json` whose GGUF file no longer exists on disk, so you can clean up stale dictionary entries.
- **Empty Directories**: Non-managed empty directories inside `MODELS_ROOT`.

### 5.2 Remove Empty Directories (`clean-empty`)

```bash
./engine-storage.sh clean-empty --dry-run    # Preview what would be removed
./engine-storage.sh clean-empty              # Remove empty non-managed directories bottom-up
```

Never touches `MODELS_ROOT` itself or internal directories of Ollama (`blobs`, `manifests*`) and Strata (`Strata`).

### 5.3 Safely Delete a Model (`purge`)

```bash
./engine-storage.sh purge SC117/Qwen4-35B-A3B-abliterated-UD-GGUF --dry-run
./engine-storage.sh purge SC117/Qwen4-35B-A3B-abliterated-UD-GGUF
```

**Built-in safety guarantees:**
- **One model at a time**: Refuses to delete an entire provider directory (e.g. `purge bartowski`) and lists the individual models inside.
- **Managed repositories are strictly protected**: Direct deletion inside `blobs`, `manifests*`, or `Strata/models` is **always forbidden** (even with `--force` or `--yes`). Use the native commands instead:
  - Ollama: `ollama list` / `ollama rm <model_name>`
  - Strata: `strata models list` / `strata models remove <model_id>`
- **Active & manifest protection**: Refuses to delete a model that is currently loaded in an engine or still referenced in `engine-models.json` (unless `--force` is passed, in which case it prints a reminder of which `model_id` entries to remove from `engine-models.json`).
- **Confirmation**: Prompts interactively before deleting unless `-y`/`--yes` is passed, and automatically cleans up the parent provider directory if it becomes empty.

For full options:

```bash
./engine-storage.sh --help
```

---

## 6. End-to-End Example

```bash
# 1. Inspect files in a Hugging Face repo
./engine-hf.sh files SC117/Qwen4-35B-A3B-abliterated-UD-GGUF main -f UD-Q4_K_M -f mmproj

# 2. Preview and download only the quantization + mmproj you need
./engine-hf.sh download SC117/Qwen4-35B-A3B-abliterated-UD-GGUF -f UD-Q4_K_M -f mmproj --dry-run
./engine-hf.sh download SC117/Qwen4-35B-A3B-abliterated-UD-GGUF -f UD-Q4_K_M -f mmproj

# 3. Add the model entry to engine-models.json, then verify
./engine-run.sh models -h
./engine-storage.sh scan

# 4. Start an engine and load the model
./engine-run.sh start llama qwen4-35b-abliterated 1
./engine-run.sh status llama

# 5. Later, reclaim disk space safely
./engine-storage.sh scan --orphans
./engine-storage.sh purge SC117/Qwen4-35B-A3B-abliterated-UD-GGUF --dry-run
./engine-storage.sh purge SC117/Qwen4-35B-A3B-abliterated-UD-GGUF
```

---

## 7. Exit Codes & Detailed Help

All scripts share the standard exit codes defined in `engine.conf`:

| Code | Constant | Meaning |
|---|---|---|
| `0` | `EXIT_SUCCESS` | Operation succeeded |
| `1` | `EXIT_ERROR` | General error, invalid arguments, or safety guard triggered |
| `2` | `EXIT_NOT_FOUND` | Script, binary, model, or target not found |
| `3` | `EXIT_ALREADY_RUNNING` | Engine is already running |
| `4` | `EXIT_NOT_RUNNING` | Engine is not running |

For detailed per-command flags and examples:
- `./engine-hf.sh --help`
- `./engine-storage.sh --help`
- `./engine-run.sh` (prints command usage)

---

## 8. Scripting, Automation & Remote UI (Dual Output & JSON)

`llm-manager` follows a strict **Dual Output Contract**:

- **`stdout`**: clean, structured **JSON** (no plain-text noise).
- **`stderr`**: human-readable logs, progress bars, and warnings (`→ [INFO] ...`).

Because the two streams are separated, you never need to scrape logs—simply redirect `stderr` with `2>/dev/null` to get a pure JSON payload ready for `jq` or any JSON parser:

```bash
./engine-run.sh status ollama 2>/dev/null | jq .
./engine-storage.sh scan --json 2>/dev/null | jq .
```

> **Default output reminder:** `engine-run.sh` emits **JSON by default** (pass `-h` to `models` for a table). `engine-storage.sh scan` emits a **formatted table by default** (pass `--json` for JSON).

### Standard JSON Envelope

Every JSON-emitting command returns a consistent API-like envelope:

```json
{
  "timestamp": "2026-12-27T11:45:00Z",
  "status": "success",
  "action": "status",
  "engine": "ollama",
  "data": {
    "state": "running",
    "port_status": "listening",
    "models_loaded": ["gemma4-12B"],
    "models_running": ["gemma4-12B"]
  }
}
```

### Example: Minimal Status Dashboard in Bash

The short script below queries the engines and storage JSON outputs to render a compact status summary (run it with `watch -n 5 ./mini-dashboard.sh` for live monitoring):

```bash
#!/bin/bash
set -e

echo "=== LLM MANAGER STATUS ==="
for eng in ollama llama strata; do
    resp=$(./engine-run.sh status "$eng" 2>/dev/null || true)
    [ -z "$resp" ] && continue
    state=$(jq -r '.data.state // "unknown"' <<< "$resp")
    models=$(jq -r '(.data.models_running // .data.models_loaded // []) | if length == 0 then "-" else join(", ") end' <<< "$resp")
    printf "  %-8s | %-10s | models: %s\n" "$eng" "$state" "$models"
done

storage=$(./engine-storage.sh scan --json 2>/dev/null || true)
if [ -n "$storage" ]; then
    jq -r '"  STORAGE  | total: \(.data.summary.total) | disk used: \(.data.disk.used_pct) | orphans: \(.data.summary.orphan_count) | missing: \(.data.summary.missing_manifest_count)"' <<< "$storage"
fi
```

Sample output:

```text
=== LLM MANAGER STATUS ===
  ollama   | stopped    | models: -
  llama    | stopped    | models: -
  strata   | running    | models: qwen4-35b-a3b
  STORAGE  | total: 179.71 GB | disk used: 50% | orphans: 10 | missing: 0
```

### Language-Agnostic & Zero-Infrastructure Remote Control

Because every command returns structured JSON just like a REST API, this exact pattern can be replicated in **any language** (Python, Node.js, Go, Rust, TUI/GUI apps, or web dashboards) without running any extra daemon, web server, or heavy infrastructure.

Even from a remote machine, a plain **SSH connection** is all you need to query status or trigger actions:

```bash
ssh user@llm-host "cd /path/to/llm-manager && ./engine-storage.sh scan --json 2>/dev/null" | jq '.data.summary'
```

