#!/usr/bin/env bash
# Prepare this release tree to run on a machine — the image bake's setup step,
# for a tree copied in by hand: write the deployment config the launcher
# reads, stand up the PostgreSQL it names when that machine has none, and put
# the desktop icon and the linger command in place. Afterwards the desktop
# icon, or ./linger-browser-launcher.sh from a shell, starts the stack.
#   ./deploy.sh --database-url postgres://user:pass@host:5432/dbname
set -euo pipefail

TREE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${TREE_DIR}/config/linger.env"
web_origin="${WEB_PUBLIC_ORIGIN:-${LINGER_WEB_URL:-http://localhost:3000}}"

log() { printf '[deploy] %s\n' "$*"; }
die() { printf '[deploy] %s\n' "$*" >&2; exit 1; }

database_url="${TEAMHUB_DATABASE_URL:-}"
while (( $# > 0 )); do
    case "$1" in
        --database-url)
            database_url="${2:-}"
            shift 2
            ;;
        *)
            die "usage: deploy.sh [--database-url postgres://user:pass@host:5432/dbname]"
            ;;
    esac
done

if [ -f "${CONFIG}" ]; then
    log "config/linger.env is already there; keeping it (remove it to write a new one)"
    database_url="$(sed -n 's/^TEAMHUB_DATABASE_URL=//p' "${CONFIG}" | tail -1)"
else
    [ -n "${database_url}" ] || die "give the database with --database-url or TEAMHUB_DATABASE_URL (PostgreSQL 17 with pgvector)"
    mkdir -p "$(dirname "${CONFIG}")"
    # The launcher loads this file into the environment, so this is every name
    # the stack needs rather than the database alone: the runner gateway the
    # Computer enrolls through, and the trusted proxies that let TeamHub tell
    # this machine's browser from another machine's. The secrets are this
    # installation's own.
    {
        printf 'TEAMHUB_DATABASE_URL=%s\n' "${database_url}"
        printf 'WEB_PUBLIC_ORIGIN=%s\n' "${web_origin}"
        printf 'AGENT_RUNNER_PUBLIC_GATEWAY_URL=ws://127.0.0.1:4319/v1/runner-gateway\n'
        printf 'TEAMHUB_TRUSTED_PROXIES=127.0.0.1/32,::1/128\n'
        printf 'TEAMHUB_SECRET_ENCRYPTION_KEY=%s\n' \
            "$(node -e 'process.stdout.write(require("node:crypto").randomBytes(32).toString("base64"))')"
        printf 'LINGER_SECRET_SEED=%s\n' \
            "$(node -e 'process.stdout.write(require("node:crypto").randomBytes(16).toString("hex"))')"
    } > "${CONFIG}"
    log "wrote config/linger.env"
fi

command -v node >/dev/null 2>&1 || die "node is not on PATH; the stack needs Node.js"

# Stand up the database before the launcher does, so a clean machine gets one
# rather than migrate's connection error. A host that is not this machine is
# the caller's own PostgreSQL to run.
ensure_database() {
    local url="${database_url}"
    local db_user db_password db_name db_host db_port redacted
    db_user="$(U="${url}" node -p "decodeURIComponent(new URL(process.env.U).username)")"
    db_password="$(U="${url}" node -p "decodeURIComponent(new URL(process.env.U).password)")"
    db_name="$(U="${url}" node -p "decodeURIComponent(new URL(process.env.U).pathname.slice(1))")"
    db_host="$(U="${url}" node -p "new URL(process.env.U).hostname")"
    db_port="$(U="${url}" node -p "new URL(process.env.U).port || '5432'")"
    [ -n "${db_name}" ] || die "the database URL names no database"
    redacted="postgres://${db_user}@${db_host}:${db_port}/${db_name}"

    if PGCONNECT_TIMEOUT=5 psql "${url}" -w -tAc "SELECT 1" >/dev/null 2>&1; then
        if [ "$(PGCONNECT_TIMEOUT=5 psql "${url}" -w -tAc \
            "SELECT 1 FROM pg_extension WHERE extname='vector'")" = "1" ]; then
            log "database: ${redacted} is ready"
            return
        fi
        log "database: enabling pgvector on ${redacted}"
        PGCONNECT_TIMEOUT=5 psql "${url}" -w -v ON_ERROR_STOP=1 \
            -c "CREATE EXTENSION IF NOT EXISTS vector"
        return
    fi

    case "${db_host}" in
        localhost | 127.0.0.1 | ::1) ;;
        *)
            die "cannot reach ${redacted}; start that PostgreSQL or fix the database URL"
            ;;
    esac
    for tool in initdb pg_ctl psql; do
        command -v "${tool}" >/dev/null 2>&1 \
            || die "${tool} is not on PATH; install PostgreSQL 17 with pgvector"
    done

    local pgdata="${HOME}/.local/pgsql/data"
    if [ ! -d "${pgdata}" ]; then
        log "database: creating the local PostgreSQL cluster in ${pgdata}"
        initdb -D "${pgdata}" --encoding=UTF8 --locale=C
    fi
    # Start this cluster when it is not up — not when the port merely answers:
    # a postmaster whose data directory is gone still does, and then fails
    # every query. Anything else holding the port makes pg_ctl say so.
    if ! pg_ctl -D "${pgdata}" status >/dev/null 2>&1; then
        log "database: starting PostgreSQL"
        pg_ctl -D "${pgdata}" -l "${HOME}/.local/pgsql/server.log" start \
            || die "could not start PostgreSQL on port ${db_port}; another server may already use it"
    fi

    log "database: creating the role, database and pgvector extension"
    psql -d postgres -v ON_ERROR_STOP=1 \
        -v db_user="${db_user}" -v db_password="${db_password}" -v db_name="${db_name}" \
        <<'SQL' \
        || die "could not provision ${redacted}; another PostgreSQL may already use port ${db_port}"
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'db_user', :'db_password')
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'db_user') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'db_name', :'db_user')
  WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db_name') \gexec
SQL
    psql -d "${db_name}" -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS vector"

    PGCONNECT_TIMEOUT=5 psql "${url}" -w -tAc "SELECT 1" >/dev/null 2>&1 \
        || die "database still unreachable at ${redacted}; see ${HOME}/.local/pgsql/server.log"
    log "database: ${redacted} is ready"
}
ensure_database

# The desktop/dock icon runs the browser launcher by absolute path, so a copy
# of this tree keeps its own entry beside the user's other applications.
# Icon= is the theme name, not a tree path: a path goes dead when the tree
# moves or its volume is gone, and this user entry overrides the image's
# /usr/share/applications/linger.desktop (Icon=linger).
applications="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
icons_dir="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps"
mkdir -p "${applications}" "${icons_dir}"
if [ -f "${TREE_DIR}/linger.png" ]; then
    cp -f "${TREE_DIR}/linger.png" "${icons_dir}/linger.png"
    log "icon installed to ${icons_dir}/linger.png"
fi
cat > "${applications}/linger.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Linger
Comment=Linger for Kan-Linux
Exec=${TREE_DIR}/linger-browser-launcher.sh
Icon=linger
Terminal=false
Categories=Office;Network;
EOF
log "desktop entry written to ${applications}/linger.desktop"

# linger by name too, the way /usr/local/bin/linger does on an installed image.
bin_dir="${LINGER_BIN_DIR:-$HOME/.local/bin}"
mkdir -p "${bin_dir}"
ln -sfn "${TREE_DIR}/linger" "${bin_dir}/linger"
log "linked ${bin_dir}/linger -> ${TREE_DIR}/linger"

# The web's first two onboarding steps — install the Computer and log it in —
# are done here, so the product never asks for them. Both need TeamHub and the
# Web proxy answering: a stack already up is used as it is, and one this
# script starts itself goes down again afterwards. Deploy prepares, the icon
# runs.
state_dir="${LINGER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/linger}"
mkdir -p "${state_dir}"
log "connecting this computer"
stack_pid=""
stack_already_up() {
    curl -fsS --max-time 2 "${web_origin}/" -H 'Accept: text/html' >/dev/null 2>&1
}
if ! stack_already_up; then
    setsid nohup "${TREE_DIR}/linger" >> "${state_dir}/deploy.log" 2>&1 < /dev/null &
    stack_pid=$!
fi
up=0
for ((attempt = 0; attempt < 60; attempt++)); do
    if stack_already_up; then
        up=1
        break
    fi
    sleep 1
done
if [ "${up}" != "1" ]; then
    [ -n "${stack_pid}" ] && kill "${stack_pid}" 2>/dev/null || true
    die "the stack did not come up; see ${state_dir}/deploy.log"
fi
# The launcher connects the computer as it starts; a second connect here
# would race it for one enrollment and lose one of the two. Wait for the
# credential instead, and say so if it never lands.
connected=0
for ((attempt = 0; attempt < 90; attempt++)); do
    if node -e '
const { readdirSync, readFileSync } = require("node:fs");
const path = require("node:path");
const root = path.join(require("node:os").homedir(), ".local/share/linger/computers");
let entries = [];
try { entries = readdirSync(root, { withFileTypes: true }); } catch { process.exit(1); }
for (const entry of entries) {
  if (!entry.isDirectory()) continue;
  try {
    const config = JSON.parse(readFileSync(path.join(root, entry.name, "config.json"), "utf8"));
    if (typeof config.runner_id === "string" && config.runner_id.length > 0) process.exit(0);
  } catch {}
}
process.exit(1);
' 2>/dev/null; then
        connected=1
        break
    fi
    sleep 1
done
if [ "${connected}" != "1" ]; then
    [ -n "${stack_pid}" ] && kill "${stack_pid}" 2>/dev/null || true
    die "this computer did not get connected; see ${state_dir}/deploy.log"
fi
if [ -n "${stack_pid}" ]; then
    kill "${stack_pid}" 2>/dev/null || true
    wait "${stack_pid}" 2>/dev/null || true
    log "the stack this started has been stopped again"
fi
log "this computer is connected"

log "ready — start the stack from the desktop icon, or ./linger-browser-launcher.sh"
