#!/usr/bin/env bash
# start.sh - start ALL local components of Pavaikoothu + ComfyUI in one go.
#
# Components started:
#   Docker (docker-compose.yml): previs-api (API + Studio UI), ollama
#     (+ ollama-init model puller), searxng, redpanda.
#   ComfyUI (supporting app), one of:
#     host   - your own install (found automatically, e.g. ~/ai-space/ComfyUI),
#              started with .venv/bin/python main.py --listen 0.0.0.0 --port 8188
#     docker - the bundled `comfyui` container (gpu profile; needs NVIDIA GPU
#              + a checkpoint in the comfyui_models volume)
#     none   - no ComfyUI (use the Placeholder backend in the Studio)
#
# Usage:
#   ./start.sh                        # auto ComfyUI mode, port from .env or 8001
#   ./start.sh --port 3000            # Studio/API on http://localhost:3000/studio
#   PREVIS_PORT=3000 ./start.sh       # same, via environment
#   ./start.sh --docker-comfy         # bundled ComfyUI container instead of host
#   ./start.sh --no-comfy             # Docker stack only
#   COMFYUI_DIR=~/ComfyUI ./start.sh  # host ComfyUI somewhere else
#   ./start.sh --dry-run              # print what would run, start nothing
#
# Stop everything with ./stop.sh (host ComfyUI started here is tracked in
# .run/comfyui.pid and stopped by stop.sh; volumes/data are kept).

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"
RUN_DIR="$REPO_DIR/.run"
LOG_DIR="$RUN_DIR/logs"
PID_FILE="$RUN_DIR/comfyui.pid"
COMFY_LOG="$LOG_DIR/comfyui.log"

DRY_RUN=0
COMFY_MODE="${COMFY_MODE:-auto}"                 # auto | host | docker | none
PREVIS_PORT="${PREVIS_PORT:-}"                   # resolved below (.env, else 8001)
COMFYUI_HOST_PORT="${COMFYUI_HOST_PORT:-8188}"   # host ComfyUI port
COMFYUI_URL="${COMFYUI_URL:-}"                   # resolved below, per mode
COMFY_DIR="${COMFYUI_DIR:-${COMFY_DIR:-}}"       # explicit host ComfyUI dir

usage() {
  cat <<'EOF'
Usage: ./start.sh [--port N] [--host-comfy | --docker-comfy | --no-comfy] [--dry-run]

  --port N         host port for the API/Studio (default: $PREVIS_PORT from .env, else 8001)
  --host-comfy     start the host ComfyUI install (auto-detected, e.g. ~/ai-space/ComfyUI)
  --docker-comfy   start the bundled ComfyUI container (needs NVIDIA GPU + checkpoint)
  --no-comfy       skip ComfyUI entirely (Placeholder backend only)
  --dry-run        print the commands that would run, without executing them
  -h, --help       show this help

Environment: PREVIS_PORT, COMFY_MODE (auto|host|docker|none), COMFYUI_DIR,
             COMFYUI_HOST_PORT (default 8188), COMFYUI_URL (explicit override)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --host-comfy) COMFY_MODE="host"; shift ;;
    --docker-comfy) COMFY_MODE="docker"; shift ;;
    --no-comfy) COMFY_MODE="none"; shift ;;
    --port)
      [[ $# -ge 2 ]] || { echo "error: --port needs a value" >&2; exit 2; }
      PREVIS_PORT="$2"; shift 2 ;;
    --port=*) PREVIS_PORT="${1#*=}"; shift ;;
    *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Last uncommented KEY=value from .env (empty if absent).
read_env_file() {
  local key="$1" val=""
  if [[ -f .env ]]; then
    val="$(grep -E "^${key}=" .env | tail -n 1 | cut -d= -f2- || true)"
    val="$(printf '%s' "$val" | sed -e 's/\r$//' -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
  fi
  printf '%s' "$val"
}

run() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

compose() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    run docker compose "$@"
  elif docker compose version >/dev/null 2>&1; then
    docker compose "$@"
  elif command -v docker-compose >/dev/null 2>&1; then
    docker-compose "$@"
  else
    echo "error: Docker Compose not found (need 'docker compose' v2 or 'docker-compose')" >&2
    exit 1
  fi
}

find_host_comfy() {
  local d
  for d in "$COMFY_DIR" "$REPO_DIR/../ComfyUI" "$HOME/ai-space/ComfyUI" \
           "$HOME/ComfyUI" "$REPO_DIR/ComfyUI"; do
    if [[ -n "$d" && -f "$d/main.py" ]]; then
      printf '%s' "$d"
      return 0
    fi
  done
  return 1
}

comfy_responding() {
  command -v curl >/dev/null 2>&1 && \
    curl -fsS --max-time 2 "http://127.0.0.1:${COMFYUI_HOST_PORT}/system_stats" >/dev/null 2>&1
}

api_responding() {
  command -v curl >/dev/null 2>&1 && { \
    curl -fsS --max-time 2 "http://127.0.0.1:${PREVIS_PORT}/healthz" >/dev/null 2>&1 || \
    curl -fsS --max-time 2 "http://127.0.0.1:${PREVIS_PORT}/health" >/dev/null 2>&1; }
}

start_host_comfy() {
  local dir="$1" py=""
  if [[ -x "$dir/.venv/bin/python" ]]; then
    py="$dir/.venv/bin/python"
  elif command -v python3 >/dev/null 2>&1; then
    py="python3"
  else
    echo "error: no python for host ComfyUI at $dir (no .venv/bin/python, no python3)" >&2
    return 1
  fi

  if [[ -f "$PID_FILE" ]]; then
    local oldpid
    oldpid="$(tr -d '[:space:]' < "$PID_FILE" || true)"
    if [[ "$oldpid" =~ ^[0-9]+$ ]] && kill -0 "$oldpid" 2>/dev/null; then
      echo "Host ComfyUI already running (pid $oldpid, tracked by start.sh)"
      return 0
    fi
    rm -f "$PID_FILE"   # stale pidfile
  fi

  if comfy_responding; then
    echo "ComfyUI already responding on port ${COMFYUI_HOST_PORT} (started outside start.sh;"
    echo "  it will NOT be stopped by stop.sh unless you stop it yourself)"
    return 0
  fi

  mkdir -p "$LOG_DIR"
  echo "Starting host ComfyUI: $py main.py --listen 0.0.0.0 --port ${COMFYUI_HOST_PORT}"
  echo "  log: $COMFY_LOG"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    run "$py" "$dir/main.py" --listen 0.0.0.0 --port "$COMFYUI_HOST_PORT"
    return 0
  fi

  pushd "$dir" >/dev/null
  nohup "$py" "$dir/main.py" --listen 0.0.0.0 --port "$COMFYUI_HOST_PORT" >>"$COMFY_LOG" 2>&1 &
  echo $! > "$PID_FILE"
  popd >/dev/null

  echo "  waiting for ComfyUI to become ready..."
  local i
  for i in $(seq 1 30); do
    if comfy_responding; then
      echo "  host ComfyUI ready on port ${COMFYUI_HOST_PORT} (pid $(cat "$PID_FILE"))"
      return 0
    fi
    sleep 2
  done
  echo "warning: host ComfyUI did not become ready within 60s; last log lines:" >&2
  tail -n 30 "$COMFY_LOG" >&2 || true
  echo "warning: continuing without it - use the Placeholder backend, or fix ComfyUI and rerun" >&2
  return 0
}

# ---- resolve config ---------------------------------------------------------
if [[ -z "$PREVIS_PORT" ]]; then PREVIS_PORT="$(read_env_file PREVIS_PORT)"; fi
PREVIS_PORT="${PREVIS_PORT:-8001}"
export PREVIS_PORT

HOST_COMFY_DIR=""
if [[ "$COMFY_MODE" == "auto" || "$COMFY_MODE" == "host" ]]; then
  HOST_COMFY_DIR="$(find_host_comfy || true)"
fi
if [[ "$COMFY_MODE" == "auto" ]]; then
  if [[ -n "$HOST_COMFY_DIR" ]]; then
    COMFY_MODE="host"
  else
    COMFY_MODE="none"
    echo "warning: no host ComfyUI found (looked in \$COMFYUI_DIR, ../ComfyUI, ~/ai-space/ComfyUI, ~/ComfyUI)"
    echo "warning: set COMFYUI_DIR=/path/to/ComfyUI, use --docker-comfy, or --no-comfy"
  fi
fi

if [[ -z "$COMFYUI_URL" ]]; then COMFYUI_URL="$(read_env_file COMFYUI_URL)"; fi
if [[ -z "$COMFYUI_URL" ]]; then
  case "$COMFY_MODE" in
    host)   COMFYUI_URL="http://host.docker.internal:${COMFYUI_HOST_PORT}" ;;
    docker) COMFYUI_URL="http://comfyui:8188" ;;
    *)      COMFYUI_URL="http://comfyui:8188" ;;
  esac
fi
export COMFYUI_URL

case "$COMFY_MODE" in
  auto|host|docker|none) ;;
  *) echo "error: invalid COMFY_MODE='$COMFY_MODE' (auto|host|docker|none)" >&2; exit 2 ;;
esac

echo "== Pavaikoothu start =="
echo "   Studio/API host port : ${PREVIS_PORT}  (container always listens on 8000 internally)"
echo "   ComfyUI mode         : ${COMFY_MODE}"
echo "   COMFYUI_URL (api)    : ${COMFYUI_URL}"

# ---- ComfyUI -----------------------------------------------------------------
case "$COMFY_MODE" in
  host)
    if [[ -z "$HOST_COMFY_DIR" ]]; then
      echo "error: COMFY_MODE=host but no ComfyUI install found; set COMFYUI_DIR=/path/to/ComfyUI" >&2
      exit 1
    fi
    start_host_comfy "$HOST_COMFY_DIR"
    ;;
  docker)
    echo "Bundled ComfyUI container will start (gpu profile; needs NVIDIA GPU + checkpoint"
    echo "in the comfyui_models volume, and host port 8188 free - stop any host ComfyUI first)"
    ;;
  none)
    echo "Skipping ComfyUI - select the Placeholder backend in the Studio"
    ;;
esac

# ---- Docker stack -------------------------------------------------------------
echo "Starting Docker stack (previs-api, ollama, searxng, redpanda...)"
if [[ "$COMFY_MODE" == "docker" ]]; then
  compose --profile gpu up -d --build
else
  compose up -d --build
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] would wait for http://127.0.0.1:${PREVIS_PORT}/healthz"
  echo "== dry-run summary =="
  echo "   Studio : http://localhost:${PREVIS_PORT}/studio"
  echo "   ComfyUI: http://localhost:${COMFYUI_HOST_PORT} (ComfyUI mode: ${COMFY_MODE})"
  exit 0
fi

echo "Waiting for API health on port ${PREVIS_PORT}..."
ready=0
for _ in $(seq 1 60); do
  if api_responding; then ready=1; break; fi
  sleep 2
done
if [[ "$ready" -ne 1 ]]; then
  echo "error: API did not become healthy on port ${PREVIS_PORT} within 120s" >&2
  echo "  check: docker compose logs -f previs-api" >&2
  exit 1
fi

echo "== Up and reachable =="
echo "   Studio : http://localhost:${PREVIS_PORT}/studio"
echo "   Health : http://localhost:${PREVIS_PORT}/healthz"
case "$COMFY_MODE" in
  host)   echo "   ComfyUI: http://localhost:${COMFYUI_HOST_PORT} (host, log: .run/logs/comfyui.log)" ;;
  docker) echo "   ComfyUI: http://localhost:8188 (docker container 'previs-comfyui')" ;;
  none)   echo "   ComfyUI: not started (Placeholder backend only)" ;;
esac
echo "   Logs   : docker compose logs -f previs-api"
echo "   Stop   : ./stop.sh"
echo "   Note   : first run pulls Ollama models in the background (docker compose logs -f ollama-init)"
