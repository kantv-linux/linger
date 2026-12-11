#!/usr/bin/env bash
# Prepare this release tree to run on a machine: write the deployment config
# the launcher reads and check the database it points at. The image bake does
# the same for /opt/linger; this is that step for a tree copied in by hand.
#   ./deploy.sh --database-url postgres://user:pass@host:5432/dbname
set -euo pipefail

TREE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${TREE_DIR}/config/linger.env"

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
    # The launcher loads this file into the environment, so only the names the
    # stack reads belong here; see config/README.txt for the rest.
    printf 'TEAMHUB_DATABASE_URL=%s\n' "${database_url}" > "${CONFIG}"
    log "wrote config/linger.env"
fi

command -v node >/dev/null 2>&1 || die "node is not on PATH; the stack needs Node.js"

# Reach the database before the launcher does, so the answer is ours and not
# migrate's. Its host and port are the caller's own PostgreSQL to run.
read -r db_host db_port < <(node -e '
let host = "", port = "5432";
try {
  const u = new URL(process.argv[1]);
  host = u.hostname;
  port = u.port || "5432";
} catch {}
console.log(host, port);
' "${database_url}")
if [ -z "${db_host}" ]; then
    die "config/linger.env carries no TEAMHUB_DATABASE_URL; write one there"
fi
if node -e '
const net = require("node:net");
const socket = net.connect({ host: process.argv[1], port: Number(process.argv[2]) });
socket.setTimeout(3000);
socket.on("connect", () => { socket.end(); process.exit(0); });
socket.on("error", () => process.exit(1));
socket.on("timeout", () => process.exit(1));
' "${db_host}" "${db_port}"; then
    log "reached PostgreSQL at ${db_host}:${db_port}"
else
    die "cannot reach PostgreSQL at ${db_host}:${db_port}; start PostgreSQL 17 with pgvector there, or fix the database URL"
fi

# The desktop/dock icon runs the browser launcher by absolute path, so a copy
# of this tree keeps its own entry beside the user's other applications.
applications="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "${applications}"
cat > "${applications}/linger.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Linger
Comment=Linger for Kan-Linux
Exec=${TREE_DIR}/linger-browser-launcher.sh
Icon=${TREE_DIR}/linger.png
Terminal=false
Categories=Office;Network;
EOF
log "desktop entry written to ${applications}/linger.desktop"

# linger by name too, the way /usr/local/bin/linger does on an installed image.
bin_dir="${LINGER_BIN_DIR:-$HOME/.local/bin}"
mkdir -p "${bin_dir}"
ln -sfn "${TREE_DIR}/linger" "${bin_dir}/linger"
log "linked ${bin_dir}/linger -> ${TREE_DIR}/linger"

log "ready — start the stack from the desktop icon, or ./linger-browser-launcher.sh"
