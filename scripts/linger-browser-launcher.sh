#!/usr/bin/env bash
# Open the Linger stack in the browser, starting it first if needed.
# Built by scripts/build.sh package; the desktop/dock icon runs this by
# absolute path (e.g. /opt/linger/linger-browser-launcher.sh).
set -euo pipefail

TREE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${LINGER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/linger}"
PID_FILE="${STATE_DIR}/stack.pids"
PORT="${PORT:-3000}"
URL="http://localhost:${PORT}/"

stack_running() {
    [ -f "${PID_FILE}" ] || return 1
    local name pid
    while read -r name pid; do
        [ -n "${pid:-}" ] && kill -0 "${pid}" 2>/dev/null && return 0
    done < "${PID_FILE}"
    return 1
}

log() { printf '[linger-browser-launcher] %s\n' "$*"; }

if stack_running; then
    log "stack already up; opening ${URL}"
else
    mkdir -p "${STATE_DIR}"
    log "starting the stack (state in ${STATE_DIR})"
    setsid nohup "${TREE_DIR}/linger" >> "${STATE_DIR}/browser-launcher.log" 2>&1 < /dev/null &
    up=0
    for _ in $(seq 1 120); do
        if curl -sf "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1; then
            up=1
            break
        fi
        sleep 0.5
    done
    if [ "${up}" != "1" ]; then
        log "stack did not answer /healthz; why is in ${STATE_DIR}/browser-launcher.log. Opening ${URL} anyway"
    fi
fi

xdg-open "${URL}" || log "could not open a browser; visit ${URL} yourself"
