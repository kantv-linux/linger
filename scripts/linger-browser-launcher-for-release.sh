#!/usr/bin/env bash
# Open the Linger stack in the browser. Whatever the previous run left behind
# is stopped first, the local database comes back up, and the stack starts
# fresh — closing the browser is enough to walk away, since the next run
# cleans up before starting again. The desktop/dock icon runs this by
# absolute path (e.g. /opt/linger/linger-browser-launcher.sh).
set -euo pipefail

TREE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${LINGER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/linger}"
PID_FILE="${STATE_DIR}/stack.pids"
PORT="${PORT:-3000}"
URL="http://localhost:${PORT}/"

log() { printf '[linger-browser-launcher] %s\n' "$*"; }

# What scripts/cleanup-devenv.sh stops before removing state, without the
# removal: the stack processes it recorded, this machine's Local Computer
# daemons, and the local PostgreSQL cluster. A process whose files are gone
# keeps its port and answers with whatever it had, which the next start
# cannot tell from a healthy one.
stop_previous() {
    if [ -f "${PID_FILE}" ]; then
        log "stopping the Linger stack"
        while read -r name pid; do
            [ -n "${pid:-}" ] && kill "${pid}" 2>/dev/null || true
        done < "${PID_FILE}"
        sleep 1
    fi
    for cli in "${HOME}/.local/bin/linger-computer-"*; do
        if [ -x "${cli}" ]; then
            log "stopping $(basename "${cli}")"
            "${cli}" daemon stop >/dev/null 2>&1 || true
        fi
    done
    if [ -d "${HOME}/.local/pgsql/data" ] && command -v pg_ctl >/dev/null 2>&1; then
        log "stopping PostgreSQL"
        pg_ctl -D "${HOME}/.local/pgsql/data" stop -m immediate >/dev/null 2>&1 || true
    fi
}

# The start half of deploy.sh's ensure_database: the stack connects the
# database but never starts it, and stop_previous just stopped it.
ensure_database() {
    if [ -d "${HOME}/.local/pgsql/data" ] && command -v pg_ctl >/dev/null 2>&1; then
        if ! pg_ctl -D "${HOME}/.local/pgsql/data" status >/dev/null 2>&1; then
            log "starting PostgreSQL"
            pg_ctl -D "${HOME}/.local/pgsql/data" -l "${HOME}/.local/pgsql/server.log" start
        fi
    fi
}

# Three passes so nothing of the previous run survives one.
stop_previous
stop_previous
stop_previous
ensure_database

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

xdg-open "${URL}" || log "could not open a browser; visit ${URL} yourself"
