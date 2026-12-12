#!/usr/bin/env bash
# Stop the Linger stack this tree started and leave it stopped. The desktop
# icon's launcher cleans up only to start again; this is the walk-away half —
# recorded stack processes, llama-server, this machine's Local Computer
# daemons, and the local PostgreSQL cluster go down, and nothing starts.
# Idempotent: running it when nothing is up is a no-op. State stays in place;
# the next ./linger-browser-launcher.sh starts fresh.
set -euo pipefail

TREE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${LINGER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/linger}"
PID_FILE="${STATE_DIR}/stack.pids"

log() { printf '[linger-browser-stop] %s\n' "$*"; }

stop_stack() {
    [ -f "${PID_FILE}" ] || return 0
    log "stopping the Linger stack"
    local name pid
    while read -r name pid; do
        [ -n "${pid:-}" ] && kill "${pid}" 2>/dev/null || true
    done < "${PID_FILE}"
    sleep 1
}

# llama-server is spawned detached as its own process group and may outlive
# stack.pids (or never land in it), so stop it by its own pid file and by
# scanning for this tree's binary. A user's own llama-server on another path
# is left alone.
stop_llama() {
    local pid_file="${STATE_DIR}/llama-server.pid" pid
    if [ -f "${pid_file}" ]; then
        pid="$(cat "${pid_file}" 2>/dev/null || true)"
        if [ -n "${pid}" ]; then
            log "stopping llama-server (${pid})"
            kill "${pid}" 2>/dev/null || true
        fi
    fi
    while read -r pid; do
        [ -n "${pid}" ] || continue
        log "stopping llama-server (${pid})"
        kill "${pid}" 2>/dev/null || true
    done < <(pgrep -f "${TREE_DIR}/bin/llama-server" 2>/dev/null || true)
    sleep 1
}

stop_local_computers() {
    local cli
    for cli in "${HOME}/.local/bin/linger-computer-"*; do
        if [ -x "${cli}" ]; then
            log "stopping $(basename "${cli}")"
            "${cli}" daemon stop >/dev/null 2>&1 || true
        fi
    done
}

stop_local_database() {
    if [ -d "${HOME}/.local/pgsql/data" ] && command -v pg_ctl >/dev/null 2>&1; then
        log "stopping PostgreSQL"
        pg_ctl -D "${HOME}/.local/pgsql/data" stop -m immediate >/dev/null 2>&1 || true
    fi
}

# Three passes so nothing of the run survives one, the same bar the
# launcher's stop_previous sets before it starts again.
stop_stack
stop_llama
stop_local_computers
stop_stack
stop_llama
stop_local_computers
stop_stack
stop_llama
stop_local_computers
stop_local_database

rm -f "${PID_FILE}" "${STATE_DIR}/llama-server.pid"
log "stack stopped"
