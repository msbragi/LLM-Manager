# LLM-Manager

A lightweight, modular Bash orchestration suite to manage, start, stop, and monitor local and remote LLM inference engines (Ollama, Llama.cpp, Strata) with a dual interactive/JSON interface.

Developed primarily to solve the complexity of managing ibrid environments (like Windows hosts from WSL2) and remote deployments via SSH without the overhead of heavy Python or dashboard solutions.

## Prerequisites

Before running the orchestrator, ensure your environment has the following tools installed:

- **Bash** (v4.0 or higher recommended)
- **`jq`** — Crucial for parsing and formatting JSON outputs (`sudo apt install jq` on Debian/Ubuntu).
- **`curl`** — Used for engine health checks and API interactions.
- **PowerShell** (Windows/WSL2 host setups only) — Required strictly for launching/stopping engine services on the Windows host side when managed from WSL2.

## Key Features

- **Multi-Engine Support:** Native orchestration for `ollama`, `llama.cpp`, and `strata` (with `vLLM` planned).
- **Cross-Platform & Hybrid Environments:** Supports native Linux, WSL2, and Windows hosts (orchestrating Windows processes from WSL2 using PowerShell bridges only when necessary, such as starting servers).
- **Remote Proxying via SSH:** `engine-run.sh` can act as a local proxy, forwarding actions securely to remote servers.
- **Dual Output Contract:** Prints clean, interactive text to `stderr` for human operators, and structured **JSON to `stdout`** for easy parsing by remote tools, scripts, or Web UIs.
- **Dynamic Modelfile Generation:** Automatically builds Ollama `Modelfiles` from local GGUF models on the fly.

---

## Project Structure

```text
.
├── engine.conf               # Global configuration and constants
├── engine-models.json        # Model registry with per-engine metadata
├── engine-templates.json     # Prompt/Model templates by family
├── engine-run.sh             # Main orchestrator & entry-point
├── engine-common.sh          # OS detection, process management, JSON formatting
├── engine-config.sh          # Config summary and model listing
├── engine-status.sh          # Cross-engine status aggregation & metrics
├── engine-system.sh          # OS-level hardware metrics (CPU, RAM, GPU, Disk)
├── logs/                     # Log directory
├── llama/                    # Llama.cpp specific scripts
├── ollama/                   # Ollama specific scripts
└── strata/                   # Strata specific scripts (Windows/ROCm)

```

Each engine subdirectory implements a consistent layout:

* `start.sh` / `stop.sh` — Manage the server lifecycle.
* `status.sh` — Check running state and active models.
* `load.sh` / `unload.sh` — Load models into VRAM/RAM or release them.
* `show.sh` / `remove.sh` — Inspect or delete models.

---

## Quick Start & Usage

### 1. Configuration

Copy and tweak your global settings in `engine.conf`:

```bash
OS_TYPE="wsl" # "wsl" or "linux"
WSL_NAT=""   # empty = automatic, "true" = NAT, "false" = mirrored
BASE_DIR="/mnt/c/LLM/engines"

# Windows directory mandatory for wsl
WIN_DIR="/mnt/c/Windows"

MODELS_ROOT="/mnt/c/Models"
VALID_ENGINES="ollama llama"

```

With `OS_TYPE="wsl"`, API calls and status checks use the Windows host's IPv4
default gateway in NAT mode and `127.0.0.1` in mirrored mode. Leave `WSL_NAT`
empty to detect the active mode using `wslinfo --networking-mode`, or set it to
`"true"` or `"false"` to force the corresponding mode. If automatic detection is
unavailable or unrecognized, the manager warns on stderr and falls back to NAT.
Older configurations without `WSL_NAT` also use automatic detection. An invalid
value or a missing required gateway causes an error. With `OS_TYPE="linux"`,
the API host remains `localhost` and `WSL_NAT` is ignored; this also applies to
engines running inside WSL itself rather than on Windows.

### 2. Run the Orchestrator

Running the script without arguments displays the interactive help alongside the JSON error contract:

```bash
./engine-run.sh

```

**Interactive Output:**

```text
Error: LLM Manager
Usage: engine-run.sh <action> [engine] [args...]
actions:
    config                           Global config
    models [-h]                      List available models (-h human readable)
    status <engine>                  Show global or engine status
    start <engine> [model] [users]   Start an engine
    stop <engine>                    Stop an engine
    load <engine> [model] [users]    Load a model
    unload <engine> <model>          Unload a model
    show <engine> <model>            Show engine details
    remove <engine> <model>          Remove a model and engine

```

### 3. Get System & Engine Status

```bash
./engine-run.sh status

```

This aggregates hardware metrics (CPU load, RAM, GPU VRAM availability, Disk space) and queries running engines, returning a comprehensive JSON payload.

---

## Standardized Static Parameters & Tagged Models

Static engine/model settings are separated from dynamic per-request client parameters:

- **Global defaults ([engine.conf](engine.conf))**: `DEFAULT_USERS`, `DEFAULT_TTL` (memory discard time, e.g. `30m`, `0`, `-1`), `DEFAULT_KV_CACHE` (`q8_0`, `f16`, `q4_0`), `DEFAULT_FLASH_ATTN`, `DEFAULT_THINKING` (`off`, `on`, `auto`), `DEFAULT_TOOLS`, `DEFAULT_GPU_LAYERS`, and `OLLAMA_MAX_LOADED_MODELS`.
- **Per-model overrides ([engine-models.json](engine-models.json))**: Optional `params` object and engine-specific `extra_params` on **both** `ollama` (Modelfile `PARAMETER` lines) and `llama` (raw `llama-server` CLI flags).
- **Precedence**: `engine.conf` defaults → model `params` → engine overrides / `extra_params` → optional CLI `[users]`.
- **Tagged variants**: Untagged model IDs (e.g. `gemma4-12B`) act as the default (e.g. RAG with `thinking: "off"`, `tools: false`). Add a tagged entry such as `gemma4-12B:chat` pointing to the same `.gguf` file with `thinking: "on"` and `tools: true` (for Ollama, `tools: true` preserves the GGUF's embedded chat template instead of overriding it with `engine-templates.json`).
- **Ollama Modelfile updates**: Existing models in Ollama's registry are reused on `load`. After editing static Modelfile parameters or `engines.ollama.extra_params`, run `./engine-run.sh remove ollama <model_id>` before `./engine-run.sh load ollama <model_id>` to rebuild the Modelfile.

```json
{
  "model_id": "gemma4-12B:chat",
  "display_name": "gemma-4-12B (Chat)",
  "family": "gemma",
  "base_ctx": 8192,
  "file_name": "gemma-4-12B-it-QAT-Q4_0.gguf",
  "params": {
    "users": 1,
    "ttl": "30m",
    "thinking": "on",
    "tools": true
  },
  "engines": {
    "ollama": {
      "loader": "gguf",
      "ollama_name": "gemma4-12B:chat",
      "extra_params": { "temperature": 0.7 }
    },
    "llama": {
      "extra_params": { "-ub": "1024", "-b": "2048" }
    }
  }
}
```

## Model Loading Strategies (`engine-models.json`)

The manager abstracts how models are handled via three loader strategies defined per model:

* `native`: Pulls and runs the model directly from the engine's official registry (e.g., Ollama library).
* `gguf`: Handles raw `.gguf` files. For Ollama, the manager dynamically generates the required `Modelfile` on load, mapping templates automatically.
* `auto`: Uses the local GGUF file if present; otherwise, falls back to a native registry pull.

*Advanced features like multimodal setups (`mmproj`) and speculative decoding (`draft_model` for llama.cpp) are supported natively through configuration.*

---

## Strata Engine (Windows/ROCm)

The `strata` engine targets a **Windows host with ROCm GPUs**, orchestrated from WSL2 via a PowerShell bridge (`strata/strata-start-win.ps1` / `strata/strata-stop-win.ps1`). It exposes an OpenAI-compatible API on port **8082** (configurable via `STRATA_PORT` / `STRATA_BIND` in `engine.conf`), with model packs stored under `STRATA_MODELS_DIR`.

### Windows Installation & Updates (`strata/strata-install-win.ps1`)

To install or update Strata cleanly inside a single engine directory (default `C:\ai\engines\Strata`) without scattering files across `AppData`, run the self-contained PowerShell installer on the Windows host:

```powershell
# Fresh install (anchors all STRATA_* env vars, installs Terminal + auto-detected GPU Engine)
.\strata\strata-install-win.ps1 -StrataDir "C:\ai\engines\Strata"

# Fresh install after removing legacy AppData\Strata leftovers (never touches Models\Strata)
.\strata\strata-install-win.ps1 -StrataDir "C:\ai\engines\Strata" -Clean

# Future updates (skips install.ps1 and runs signed `strata update` in place)
.\strata\strata-install-win.ps1 -UpdateOnly
```

Both `strata-start-win.ps1` and `strata-stop-win.ps1` also set all `STRATA_*` directory variables (`STRATA_DATA_DIR`, `STRATA_HOME`, `STRATA_COMPONENTS_DIR`, `STRATA_INSTALL_DIR`, `STRATA_RUNTIME_DIR`, `STRATA_STATE_DIR`, `STRATA_PROFILE_DIR`, `STRATA_SETTINGS_FILE`) relative to `$StrataDir`.

Instead of loader strategies (`native`/`gguf`/`auto`), Strata models are described as **model packs** in an `engines.strata` block of `engine-models.json`:

```json
{
  "model_id": "qwen4-35b-a3b",
  "engines": {
    "strata": {
      "strata_model_id": "qwen4-35b-a3b-balanced",
      "preset": "",
      "model": "balanced",
      "family": "qwen4-35b-a3b",
      "ple": "q4",
      "vision": "off",
      "effort": "low",
      "context": "64k",
      "parallel": 1,
      "extra_params": {
        "--cache-dir": "C:\\Program Data\\strata cache",
        "--threads": "8"
      }
    }
  }
}
```

* `strata_model_id` — id reported by the server's `/v1/models` endpoint (used by `status.sh` / `show.sh`).
* `preset` — optional named pack; when set, start passes `-Preset` instead of the individual `-Model` / `-Family` / `-Ple` / `-Vision` flags.
* `extra_params` — raw Strata CLI flags: `true` passes the key alone (`--flash`), `false` omits it, and a value passes `--key value` (values containing spaces are quoted).
* Context/parallel resolve as `engines.strata` → model `params` → defaults; `start.sh [model_id] [users]` emits a single JSON envelope with the resolved state.

Supported actions: `start`, `stop`, `status`, `load <model> [users]`, `unload <model>` (POSTs `/unload`), `show <model>` (`remove` is not supported for Strata). On native Linux (`OS_TYPE="linux"`), start additionally requires a local `strata` binary; without it the manager exits with code `2` and a JSON error envelope.

---

## Future Work / Roadmap

* Complete vLLM engine integration.
* Implement an SSH security sandbox (ForceCommand validation).
* Refactor startup health-checks from fixed `sleep` intervals to proactive retry loops.

## License

This project is open-source and available under the [MIT License](https://opensource.org/licenses/MIT).

---
