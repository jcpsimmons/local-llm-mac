#!/usr/bin/env bash
#
# Local LLM Setup for macOS (Apple Silicon)
#
# Read every line of this script before running it. Nothing is hidden or
# obfuscated, no analytics are sent anywhere, and --dry-run prints every
# action before touching your computer.
#
# What this script does:
#   1. Verifies macOS and reads your Apple chip + unified memory via sysctl.
#   2. Recommends Qwen4-35B-A3B (>= 64 GB) or Inkling-2-Mini (< 64 GB, with a
#      quantization sized to your memory) and lets you pick or override it.
#   3. Installs Homebrew (if missing), hf, ollama, and pi.
#   4. Starts `ollama serve` if port 11434 is not already listening.
#   5. Pulls your chosen GGUF model via `ollama pull`.
#   6. Backs up ~/.pi/agent/models.json (if present) and writes a clean stock
#      config pointing Pi to http://localhost:11434/v1.
#   7. Runs a quick `curl` sanity check against the local OpenAI-compatible API.
#
# Usage:
#   ./setup.sh [--model qwen4|inkling2] [--quant <tag>] [--yes] [--dry-run] [--help]

set -euo pipefail

# ---------------------------------------------------------------------------
# Model catalog
# ---------------------------------------------------------------------------
QWEN4_KEY="qwen4"
QWEN4_LABEL="Qwen4-35B-A3B"
QWEN4_ID="hf.co/unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"
QWEN4_SIZE="35.2 GB"

INKLING2_KEY="inkling2"
INKLING2_LABEL="Inkling-2-Mini"
INKLING2_REPO="hf.co/unsloth/Inkling-2-Mini-GGUF"
# INKLING2_ID and INKLING2_SIZE are set after memory detection (see step 2),
# because the right quantization depends on how much unified memory you have.

# Qwen4's UD-Q4_K_M is 35.2 GB, so recommend it only where it fits with room
# for the KV cache. macOS lets the GPU use roughly 2/3 to 3/4 of unified memory.
QWEN4_MIN_GB=64

OLLAMA_HOST_URL="http://localhost:11434"
OLLAMA_API_URL="${OLLAMA_HOST_URL}/v1"
PI_AGENT_DIR="${HOME}/.pi/agent"
PI_MODELS_FILE="${PI_AGENT_DIR}/models.json"

# ---------------------------------------------------------------------------
# CLI flags
# ---------------------------------------------------------------------------
DRY_RUN=0
AUTO_YES=0
MODEL_OVERRIDE=""
QUANT_OVERRIDE=""

usage() {
  cat <<'EOF'
Usage: ./setup.sh [options]

Options:
  --model <qwen4|inkling2>  Select a model directly instead of using the prompt
  --quant <tag>             Inkling-2-Mini quantization to pull (e.g. UD-Q4_K_XL),
                            instead of the one picked for your memory
  -y, --yes                 Accept the hardware-recommended model non-interactively
  --dry-run                 Print every command and file write without changing anything
  -h, --help                Show this help text and exit
EOF
}

normalize_model_flag() {
  local raw="$1"
  local lower
  lower="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    qwen4|qwen4-35b-a3b)
      printf '%s\n' "$QWEN4_KEY"
      ;;
    inkling2|inkling-2-mini)
      printf '%s\n' "$INKLING2_KEY"
      ;;
    *)
      echo "Error: Unknown --model value '$raw'. Expected 'qwen4' or 'inkling2'." >&2
      exit 1
      ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model)
      if [[ $# -lt 2 ]]; then
        echo "Error: --model requires a value ('qwen4' or 'inkling2')." >&2
        exit 1
      fi
      MODEL_OVERRIDE="$(normalize_model_flag "$2")"
      shift 2
      ;;
    --model=*)
      MODEL_OVERRIDE="$(normalize_model_flag "${1#*=}")"
      shift
      ;;
    --quant)
      if [[ $# -lt 2 ]]; then
        echo "Error: --quant requires a value (e.g. 'UD-Q3_K_XL')." >&2
        exit 1
      fi
      QUANT_OVERRIDE="$2"
      shift 2
      ;;
    --quant=*)
      QUANT_OVERRIDE="${1#*=}"
      shift
      ;;
    -y|--yes)
      AUTO_YES=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option '$1'." >&2
      usage >&2
      exit 1
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
section() {
  printf '\n==> %s\n' "$1"
}

run_cmd() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

is_ollama_listening() {
  curl -fsS --max-time 2 "${OLLAMA_HOST_URL}/api/tags" >/dev/null 2>&1
}

ensure_brew_in_path() {
  if command -v brew >/dev/null 2>&1; then
    return 0
  fi
  if [[ -x /opt/homebrew/bin/brew ]]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
    return 0
  fi
  if [[ -x /usr/local/bin/brew ]]; then
    eval "$(/usr/local/bin/brew shellenv)"
    return 0
  fi
  return 1
}

# Include common user-local install locations when checking existing binaries.
export PATH="${HOME}/.local/bin:${HOME}/.pi/bin:${PATH}"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "Running in --dry-run mode. No files will be written and no packages will be installed."
fi

# ---------------------------------------------------------------------------
# 1. Verify macOS
# ---------------------------------------------------------------------------
section "Checking operating system"
OS_NAME="$(uname -s)"
if [[ "$OS_NAME" != "Darwin" ]]; then
  echo "This script only automates macOS setup (detected: ${OS_NAME})."
  echo "On Linux or Windows:"
  echo "  1. Install Ollama from https://ollama.com"
  echo "  2. Install Pi from https://pi.dev"
  echo "  3. Copy pi-models.json to ~/.pi/agent/models.json (pointing at ${OLLAMA_API_URL})"
  exit 1
fi

ARCH_NAME="$(uname -m)"
echo "OS: macOS (${ARCH_NAME})"
if [[ "$ARCH_NAME" != "arm64" ]]; then
  echo "Note: This setup is tuned for Apple Silicon unified memory, continuing anyway."
fi

# ---------------------------------------------------------------------------
# 2. Detect Apple Silicon chip and unified memory
# ---------------------------------------------------------------------------
section "Detecting hardware"
CHIP_NAME="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "$ARCH_NAME")"
MEM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
if ! [[ "$MEM_BYTES" =~ ^[0-9]+$ ]] || [[ "$MEM_BYTES" -le 0 ]]; then
  echo "Error: Could not read system memory via 'sysctl -n hw.memsize'." >&2
  exit 1
fi
MEM_GB=$(( MEM_BYTES / 1024 / 1024 / 1024 ))

echo "Chip:   ${CHIP_NAME}"
echo "Memory: ${MEM_GB} GB unified memory"

# Pick an Inkling-2-Mini quantization that leaves room for the KV cache.
# File sizes are from the unsloth/Inkling-2-Mini-GGUF repo.
INKLING2_TOO_SMALL=0
if [[ -n "$QUANT_OVERRIDE" ]]; then
  INKLING2_QUANT="$QUANT_OVERRIDE"; INKLING2_SIZE="see Hugging Face"
elif (( MEM_GB >= 48 )); then INKLING2_QUANT="UD-Q8_K_XL"; INKLING2_SIZE="22.9 GB"
elif (( MEM_GB >= 32 )); then INKLING2_QUANT="UD-Q4_K_XL"; INKLING2_SIZE="17.6 GB"
elif (( MEM_GB >= 20 )); then INKLING2_QUANT="UD-Q3_K_XL"; INKLING2_SIZE="13.6 GB"
elif (( MEM_GB >= 14 )); then INKLING2_QUANT="UD-Q2_K_XL"; INKLING2_SIZE="9.1 GB"
else
  INKLING2_QUANT="UD-IQ1_S"; INKLING2_SIZE="7.8 GB"; INKLING2_TOO_SMALL=1
fi
INKLING2_ID="${INKLING2_REPO}:${INKLING2_QUANT}"

# ---------------------------------------------------------------------------
# 3. Recommend a model and let the user choose
# ---------------------------------------------------------------------------
section "Model recommendation"
if (( MEM_GB >= QWEN4_MIN_GB )); then
  RECOMMENDED_KEY="$QWEN4_KEY"
  RECOMMENDED_NUM="1"
  echo "Recommended: ${QWEN4_LABEL} (${QWEN4_ID}, ${QWEN4_SIZE})"
  echo "Why: With ${MEM_GB} GB unified memory, you get a big step up in coding and"
  echo "     agentic capability while keeping enough headroom for the KV cache."
else
  RECOMMENDED_KEY="$INKLING2_KEY"
  RECOMMENDED_NUM="2"
  echo "Recommended: ${INKLING2_LABEL} (${INKLING2_ID}, ${INKLING2_SIZE})"
  echo "Why: With ${MEM_GB} GB unified memory, this quantization of Inkling-2-Mini"
  echo "     fits alongside the KV cache without pushing your system into swap."
  if [[ "$INKLING2_TOO_SMALL" -eq 1 ]]; then
    echo "Warning: even the smallest Inkling-2-Mini file (${INKLING2_SIZE}) is close to"
    echo "         all of your ${MEM_GB} GB of memory, so expect heavy swapping."
  fi
fi

SELECTED_KEY=""
if [[ -n "$MODEL_OVERRIDE" ]]; then
  SELECTED_KEY="$MODEL_OVERRIDE"
  echo "Model override (--model): ${SELECTED_KEY}"
elif [[ "$AUTO_YES" -eq 1 ]]; then
  SELECTED_KEY="$RECOMMENDED_KEY"
  echo "Accepted recommended model (--yes): ${SELECTED_KEY}"
else
  echo ""
  echo "Choose a model to download and configure:"
  echo "  [1] ${QWEN4_LABEL}   (${QWEN4_ID}, ${QWEN4_SIZE})"
  echo "  [2] ${INKLING2_LABEL}  (${INKLING2_ID}, ${INKLING2_SIZE})"
  while true; do
    printf 'Enter 1 or 2 [default: %s]: ' "$RECOMMENDED_NUM"
    if ! IFS= read -r choice; then
      choice="$RECOMMENDED_NUM"
      echo "$choice"
    fi
    choice="${choice:-$RECOMMENDED_NUM}"
    case "$choice" in
      1)
        SELECTED_KEY="$QWEN4_KEY"
        break
        ;;
      2)
        SELECTED_KEY="$INKLING2_KEY"
        break
        ;;
      *)
        echo "Please enter 1 or 2 (or press Enter for ${RECOMMENDED_NUM})."
        ;;
    esac
  done
fi

if [[ "$SELECTED_KEY" == "$QWEN4_KEY" ]]; then
  SELECTED_LABEL="$QWEN4_LABEL"
  SELECTED_ID="$QWEN4_ID"
  if (( MEM_GB < QWEN4_MIN_GB )); then
    echo "Warning: ${QWEN4_LABEL} (${QWEN4_SIZE}) is too large to fit comfortably in ${MEM_GB} GB and will likely swap."
  fi
else
  SELECTED_LABEL="$INKLING2_LABEL"
  SELECTED_ID="$INKLING2_ID"
fi

echo "Selected model: ${SELECTED_LABEL} (${SELECTED_ID})"

# ---------------------------------------------------------------------------
# 4. Install Homebrew if missing
# ---------------------------------------------------------------------------
section "Checking Homebrew"
if ensure_brew_in_path; then
  echo "Homebrew already installed: $(command -v brew)"
else
  echo "Homebrew not found. Installing Homebrew..."
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo '[dry-run] /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
    echo '[dry-run] eval "$(/opt/homebrew/bin/brew shellenv)"'
  else
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    ensure_brew_in_path || {
      echo "Error: Homebrew installed, but 'brew' was not found in /opt/homebrew/bin or /usr/local/bin." >&2
      exit 1
    }
  fi
fi

# ---------------------------------------------------------------------------
# 5. Install hf, ollama, and pi
# ---------------------------------------------------------------------------
section "Checking hf (Hugging Face CLI)"
if command -v hf >/dev/null 2>&1; then
  echo "hf already installed: $(command -v hf)"
else
  run_cmd brew install hf
fi

section "Checking Ollama"
if command -v ollama >/dev/null 2>&1; then
  echo "ollama already installed: $(command -v ollama)"
else
  run_cmd brew install ollama
fi

section "Checking Pi"
if command -v pi >/dev/null 2>&1; then
  echo "pi already installed: $(command -v pi)"
else
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo '[dry-run] curl -fsSL https://pi.dev/install.sh | sh'
  else
    curl -fsSL https://pi.dev/install.sh | sh
  fi
fi

# ---------------------------------------------------------------------------
# 6. Start ollama serve if port 11434 is not listening
# ---------------------------------------------------------------------------
section "Ensuring Ollama server is running on port 11434"
if is_ollama_listening; then
  echo "Ollama server is already listening at ${OLLAMA_HOST_URL}"
else
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo '[dry-run] mkdir -p "$HOME/.ollama"'
    echo '[dry-run] nohup ollama serve >"$HOME/.ollama/serve.log" 2>&1 &'
    echo "[dry-run] Wait up to 20s for ${OLLAMA_HOST_URL}/api/tags to respond"
  else
    mkdir -p "${HOME}/.ollama"
    nohup ollama serve >"${HOME}/.ollama/serve.log" 2>&1 &
    OLLAMA_STARTED=0
    for _ in $(seq 1 20); do
      if is_ollama_listening; then
        OLLAMA_STARTED=1
        break
      fi
      sleep 1
    done
    if [[ "$OLLAMA_STARTED" -ne 1 ]]; then
      echo "Error: ollama serve did not respond on ${OLLAMA_HOST_URL} within 20s." >&2
      echo "Check ${HOME}/.ollama/serve.log for details." >&2
      exit 1
    fi
    echo "Ollama server started at ${OLLAMA_HOST_URL} (log: ${HOME}/.ollama/serve.log)"
  fi
fi

# ---------------------------------------------------------------------------
# 7. Pull the selected model
# ---------------------------------------------------------------------------
section "Pulling ${SELECTED_LABEL} via Ollama"
run_cmd ollama pull "$SELECTED_ID"

# ---------------------------------------------------------------------------
# 8. Back up and write ~/.pi/agent/models.json
# ---------------------------------------------------------------------------
section "Configuring Pi (${PI_MODELS_FILE})"
MODELS_JSON_CONTENT="$(cat <<EOF
{
  "\$schema": "https://pi.dev/schemas/models.schema.json",
  "providers": {
    "ollama": {
      "baseUrl": "${OLLAMA_API_URL}",
      "api": "openai-completions",
      "apiKey": "ollama",
      "models": [
        {
          "id": "${SELECTED_ID}",
          "name": "${SELECTED_LABEL} (Local Ollama)",
          "contextWindow": 32768
        }
      ]
    }
  }
}
EOF
)"

if [[ -f "$PI_MODELS_FILE" ]]; then
  BACKUP_FILE="${PI_MODELS_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
  echo "Existing ${PI_MODELS_FILE} found; backing up to ${BACKUP_FILE}"
  run_cmd cp "$PI_MODELS_FILE" "$BACKUP_FILE"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] mkdir -p ${PI_AGENT_DIR}"
  echo "[dry-run] Write ${PI_MODELS_FILE}:"
  printf '%s\n' "$MODELS_JSON_CONTENT"
else
  mkdir -p "$PI_AGENT_DIR"
  printf '%s\n' "$MODELS_JSON_CONTENT" > "$PI_MODELS_FILE"
  echo "Wrote ${PI_MODELS_FILE}"
fi

# ---------------------------------------------------------------------------
# 9. Sanity test against Ollama's OpenAI-compatible endpoint
# ---------------------------------------------------------------------------
section "Running API sanity check"
SANITY_PAYLOAD="$(cat <<EOF
{"model":"${SELECTED_ID}","messages":[{"role":"user","content":"Reply with OK and nothing else."}],"max_tokens":16,"temperature":0}
EOF
)"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] curl -fsS ${OLLAMA_API_URL}/chat/completions -H 'Content-Type: application/json' -H 'Authorization: Bearer ollama' -d '${SANITY_PAYLOAD}'"
else
  SANITY_RESPONSE="$(curl -fsS "${OLLAMA_API_URL}/chat/completions" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ollama" \
    -d "$SANITY_PAYLOAD")"
  echo "Local API responded:"
  if command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "$SANITY_RESPONSE" | python3 -m json.tool
  else
    printf '%s\n' "$SANITY_RESPONSE"
  fi
fi

section "Done"
echo "Model ready: ${SELECTED_ID}"
echo "Pi config:   ${PI_MODELS_FILE}"
echo ""
echo "Next steps:"
echo "  1. Open a project folder and run: pi"
echo "  2. Inside Pi, run /model and pick ${SELECTED_LABEL} (under ollama)"
echo "  3. Optional: run 'hf auth login' if you also want to download GGUFs directly with hf"
