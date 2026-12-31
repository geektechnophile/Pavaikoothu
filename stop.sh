#!/usr/bin/env bash
# stop.sh - stop ALL local components started by ./start.sh:
#   * host ComfyUI (the instance start.sh launched, tracked in .run/comfyui.pid;
#     an untracked host ComfyUI from the same install dir is also stopped
#     unless --keep-comfy is given)
#   * the Docker stack (previs-api, ollama, searxng, redpanda, and the bundled
#     comfyui container if the gpu profile was used)
#
# Volumes/data are KEPT by default (Ollama models, previs data, ... survive a
# stop/start cycle). Pass --volumes only if you really want to delete them.
#
# Usage:
#   ./stop.sh                  # stop host ComfyUI + Docker stack (keep volumes)
#   ./stop.sh --keep-comfy     # stop Docker stack only, leave host ComfyUI running
#   ./stop.sh --volumes        # also delete Docker volumes (destructive!)
#   ./stop.sh --dry-run        # print what would run, stop nothing
#
# Safe to run repeatedly / when nothing is running.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"
RUN_DIR="$REPO_DIR/.run"
PID_FILE="$RUN_DIR/comfyui.pid"

DRY_RUN=0
KEEP_COMFY=0
WITH_VOLUMES=0
COMFY_DIR="${COMFYUI_DIR:-${COMFY_DIR:-}}"

usage() {
  cat <<'EOF'
Usage: ./stop.sh [--keep-comfy] [--volumes] [--dry-run]

  --keep-comfy   do not stop the host ComfyUI (Docker stack still stops)
  --volumes      also delete Docker volumes (previs data, Ollama models, ...)
                 WARNING: destructive, next start re-downloads models
  --dry-run      print the commands that would run, without executing them
  -h, --help     show this help

Environment: COMFYUI_DIR (host ComfyUI install dir, for untracked instances)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep-comfy) KEEP_COMFY=1; shift ;;
    --volumes) WITH_VOLUMES=1; shift ;;
    *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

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

# Show a command instead of running it (dry-run), or run it.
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
    echo "warning: Docker Compose not found - skipping Docker stack stop" >&2
    return 1
  fi
}

kill_pid() {
  local pid="$1"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    run kill "$pid"
    return 0
  fi
  kill "$pid" 2>/dev/null || return 0
  local _i
  for _i in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.5
  done
  echo "  pid $pid still alive after 10s - sending SIGKILL"
  kill -9 "$pid" 2>/dev/null || true
}

pid_is_our_comfy() {
  # True if $1 is a live process whose cmdline contains main.py (when /proc
  # is readable, e.g. Linux/WSL). On systems without /proc, assume true.
  local pid="$1"
  if [[ -r "/proc/${pid}/cmdline" ]]; then
    tr '\0' ' ' < "/proc/${pid}/cmdline" | grep -q "main.py"
  else
    return 0
  fi
}

stop_host_comfy() {
  if [[ "$KEEP_COMFY" -eq 1 ]]; then
    echo "Keeping host ComfyUI running (--keep-comfy)"
    return 0
  fi

  local stopped=0

  if [[ -f "$PID_FILE" ]]; then
    local pid
    pid="$(tr -d '[:space:]' < "$PID_FILE" || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      if pid_is_our_comfy "$pid"; then
        echo "Stopping host ComfyUI (pid $pid from .run/comfyui.pid)..."
        kill_pid "$pid"
        stopped=1
      else
        echo "warning: pid $pid from .run/comfyui.pid is not a ComfyUI process - ignoring stale pidfile"
      fi
    else
      echo "Host ComfyUI pidfile is stale (process gone) - clearing it"
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
      run rm -f "$PID_FILE"
    else
      rm -f "$PID_FILE"
    fi
  fi

  # Fallback: a ComfyUI started manually (not via start.sh) in the discovered
  # install dir. Its cmdline contains the absolute ".../ComfyUI/main.py" path
  # when launched by start.sh, or the venv path otherwise; match the install
  # dir name + main.py to be specific to this user's ComfyUI.
  if [[ "$stopped" -eq 0 ]]; then
    local comfy_dir
    comfy_dir="$(find_host_comfy || true)"
    if [[ -n "$comfy_dir" ]] && command -v pgrep >/dev/null 2>&1; then
      local pids pid
      pids="$(pgrep -f "$comfy_dir/main.py" 2>/dev/null || true)"
      if [[ -n "$pids" ]]; then
        for pid in $pids; do
          echo "Stopping (untracked) host ComfyUI pid $pid from $comfy_dir/main.py..."
          kill_pid "$pid"
          stopped=1
        done
      fi
    fi
  fi

  if [[ "$stopped" -eq 0 ]]; then
    echo "Host ComfyUI: not running (nothing tracked/untracked found)"
  fi
}

echo "== Pavaikoothu stop =="

stop_host_comfy

echo "Stopping Docker stack (previs-api, ollama, searxng, redpanda, comfyui container if any)..."
# --profile gpu is included so a bundled ComfyUI container started with
# --docker-comfy is also removed; it is a no-op if it was never started.
if [[ "$WITH_VOLUMES" -eq 1 ]]; then
  echo "WARNING: --volumes given - Docker volumes (data + Ollama models) will be DELETED"
  compose --profile gpu down --volumes || true
else
  compose --profile gpu down || true
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] nothing was stopped"
else
  echo "== Stopped =="
  echo "   Volumes kept (use ./stop.sh --volumes to delete them)"
  echo "   Restart anytime with ./start.sh"
fi
