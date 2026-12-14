#!/usr/bin/env bash
#
# build.sh — build a locally runnable Linger (TeamHub + Node Services + Web).
#
# Run from the repository root:
#   ./scripts/build.sh preflight   check host prerequisites
#   ./scripts/build.sh build       install deps, compile, build the Computer
#                                  release, assemble out/linger/
#   ./scripts/build.sh package     build the relocatable release tree
#                                  out/package/Linger-<version>-for-kanlinux
#                                  and its tarball
#   ./scripts/build.sh package_run  start that release tree (self-contained
#                                  run of the package, not the dev tree)
#   ./scripts/build.sh package_stop stop it and the local database
#   ./scripts/build.sh run         ensure the local database, start the stack
#   ./scripts/build.sh stop        stop the stack and the local database
#   ./scripts/build.sh clean       remove out/
#   ./scripts/build.sh help        show this help
#
# The development tree (out/linger/) maps onto a local install layout:
#   linger          start script for the local stack
#   bin/            teamhub, migrate, account (Go)
#   web/            static Web bundle
#   services/       Node Services (dist/, prompts/, this checkout's node_modules)
#   config/         VERSION and notes
#
# Node Services still resolves workspace packages from this checkout, so the
# development tree is runnable in place on a developer machine. `package`
# produces the self-contained tree the OS ships (system Node, no voice, no
# Electron, no bundled PostgreSQL) plus the managed llama-server runtime
# staged from the ggml-hexagon x86-64 engine build.
#
# Telemetry, logs and PIDs go under .linger-runtime/ — never secrets.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"

OUT_DIR="${PROJECT_ROOT}/out"
RELEASE_NAME="linger"
RELEASE_PATH="${OUT_DIR}/${RELEASE_NAME}"
RUNTIME_DIR="${PROJECT_ROOT}/.linger-runtime/build"
LOG_DIR="${RUNTIME_DIR}/logs"
# The release tree's own version, hand-maintained and deliberately decoupled
# from the upstream tree (whose workspace root carries a placeholder version).
# It names the tree and its tarball (Linger-<version>-for-kanlinux) and is the
# version a human reads off the tree: config/VERSION and the READMEs.
LINGER_FOR_KANLINUX_VERSION="0.2.4"
VERSION="${LINGER_FOR_KANLINUX_VERSION}"
# The release tree the package verb builds and the package_run/package_stop
# verbs drive; one definition so the three cannot drift apart.
PACKAGE_TREE="${OUT_DIR}/package/Linger-${LINGER_FOR_KANLINUX_VERSION}-for-kanlinux"
# PIDs and the owner account the package launcher writes. The launcher honors
# LINGER_STATE_DIR; default one place under .linger-runtime/ so tests never
# touch the image's XDG state.
PACKAGE_STATE_DIR="${LINGER_STATE_DIR:-${PROJECT_ROOT}/.linger-runtime/package}"

# Host toolchain pins (see CONTRIBUTING.md / .node-version / apps/*/go.mod).
NODE_MIN="26.5.0"
NODE_MAX="27"
PNPM_PIN="11.7.0"
GO_MIN="1.26.0"

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
NC=$'\033[0m'

log()  { printf '%s[%s]%s %s\n' "${GREEN}" "$(date '+%Y-%m-%d %H:%M:%S')" "${NC}" "$*"; }
warn() { printf '%s[warning]%s %s\n' "${YELLOW}" "${NC}" "$*" >&2; }
die()  { printf '%s[error]%s %s\n' "${RED}" "${NC}" "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# version helpers
# ---------------------------------------------------------------------------

version_ge() {
    # version_ge A B  →  true when A >= B (dotted numeric)
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

version_lt() {
    [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ] && [ "$1" != "$2" ]
}

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------

check_command() {
    local name="$1" hint="$2"
    command -v "${name}" >/dev/null 2>&1 || die "missing '${name}' — ${hint}"
}

# npm's global bin directory. A fresh OS often symlinks only node/npm/npx onto
# PATH, so `npm install -g pnpm` lands in this directory and stays invisible to
# command -v (prefix /opt/node with just /usr/local/bin/{node,npm,npx} is the
# shape that breaks a PATH-only check).
npm_global_bin() {
    local prefix
    prefix="$(npm prefix -g 2>/dev/null)" || return 1
    [ -n "${prefix}" ] && [ -d "${prefix}/bin" ] || return 1
    printf '%s\n' "${prefix}/bin"
}

# Print the absolute path of the pnpm this host already has, or fail.
# PATH first — the user's own choice wins, and a wrong version is warn-only
# later — then the two locations npm installs into that may be off PATH.
find_pnpm() {
    local dir candidate
    if command -v pnpm >/dev/null 2>&1; then
        command -v pnpm
        return 0
    fi
    for dir in "${HOME:?HOME is required}/.local/bin" "$(npm_global_bin || true)"; do
        [ -n "${dir}" ] || continue
        candidate="${dir}/pnpm"
        if [ -x "${candidate}" ]; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

# Put the directory that holds pnpm on PATH for this process, and append the
# same export to the existing shell start files so a new shell finds it too.
# Append-only: a user-writable directory must not shadow system commands.
# A directory already on PATH needs no export and no profile entry.
use_pnpm_dir() {
    local bin_dir="$1" line file
    case ":${PATH}:" in
        *":${bin_dir}:"*) return 0 ;;
        *) export PATH="${PATH:+${PATH}:}${bin_dir}" ;;
    esac
    line="export PATH=\"\$PATH:${bin_dir}\""
    for file in "${HOME}/.bashrc" "${HOME}/.bash_profile" "${HOME}/.profile"; do
        [ -f "${file}" ] || continue
        grep -Fqx "${line}" "${file}" 2>/dev/null && continue
        printf '%s\n' "${line}" >>"${file}" \
            || warn "could not append PATH export to ${file}"
    done
}

# Resolve pnpm, installing the packageManager pin when the host has none.
# Global npm first (matches the usual Node install); when that cannot write
# (root-owned prefix) fall back to the user prefix, which needs no sudo.
ensure_pnpm() {
    local pnpm_hint="install pnpm ${PNPM_PIN}: npm install -g pnpm@${PNPM_PIN}"
    local pnpm_bin bin_dir

    pnpm_bin="$(find_pnpm)" || pnpm_bin=""

    if [ -z "${pnpm_bin}" ]; then
        command -v npm >/dev/null 2>&1 \
            || die "missing 'pnpm' — ${pnpm_hint} (npm not found either; install Node.js ${NODE_MIN}+ first)"

        log "pnpm: installing ${PNPM_PIN} (not found)"
        if npm install -g "pnpm@${PNPM_PIN}" >/dev/null 2>&1; then
            log "pnpm: installed ${PNPM_PIN} with npm -g"
        else
            log "pnpm: npm -g failed; installing ${PNPM_PIN} into ${HOME}/.local"
            mkdir -p "${HOME}/.local"
            npm install -g --prefix "${HOME}/.local" "pnpm@${PNPM_PIN}" \
                || die "failed to install pnpm ${PNPM_PIN} — ${pnpm_hint}, or: npm install -g --prefix \"\$HOME/.local\" pnpm@${PNPM_PIN}"
        fi
        pnpm_bin="$(find_pnpm)" || pnpm_bin=""
    fi

    [ -n "${pnpm_bin}" ] \
        || die "pnpm ${PNPM_PIN} not found — checked PATH, ${HOME}/.local/bin and $(npm_global_bin 2>/dev/null || printf '%s' '<npm global bin>'); ${pnpm_hint}"

    bin_dir="$(dirname "${pnpm_bin}")"
    use_pnpm_dir "${bin_dir}"
    log "pnpm: ready at ${pnpm_bin}"
}

preflight() {
    log "preflight: checking host tools for Linger ${VERSION}"

    check_command node  "install Node.js ${NODE_MIN}+ (see .node-version)"
    ensure_pnpm
    check_command go    "install Go ${GO_MIN}+ (see apps/teamhub/go.mod)"
    check_command psql  "install PostgreSQL 17 with pgvector (see docs/local-postgresql.md)"
    check_command pg_config "PostgreSQL development files are required to verify pgvector"

    # Node: >= NODE_MIN, < NODE_MAX (package.json engines)
    local node_raw node_ver
    node_raw="$(node -v)"
    node_ver="${node_raw#v}"
    version_ge "${node_ver}" "${NODE_MIN}" \
        || die "Node ${node_raw} is older than ${NODE_MIN}"
    version_lt "${node_ver}" "${NODE_MAX}" \
        || die "Node ${node_raw} is newer than ${NODE_MAX} (package.json engines)"

    # pnpm: pin the lockfile version (packageManager field).
    local pnpm_ver
    pnpm_ver="$(pnpm -v)"
    if [ "${pnpm_ver}" != "${PNPM_PIN}" ]; then
        warn "pnpm ${pnpm_ver} differs from packageManager pin ${PNPM_PIN}; continuing"
    fi

    # Go: go.mod toolchain go1.26.5
    local go_ver
    go_ver="$(go env GOVERSION)"
    go_ver="${go_ver#go}"
    version_ge "${go_ver}" "${GO_MIN}" \
        || die "Go ${go_ver} is older than ${GO_MIN}"

    # PostgreSQL 17 + pgvector (hard requirement for TeamHub / Memory).
    local pg_ver pgvector_so pgvector_control
    pg_ver="$(pg_config --version 2>/dev/null | awk '{print $2}')"
    case "${pg_ver}" in
        17.*) log "preflight: PostgreSQL ${pg_ver}" ;;
        "")   die "pg_config did not report a version" ;;
        *)    die "PostgreSQL ${pg_ver} found; Linger expects 17.x (see CONTRIBUTING.md)" ;;
    esac
    pgvector_so="$(pg_config --pkglibdir 2>/dev/null)/vector.so"
    pgvector_control="$(pg_config --sharedir 2>/dev/null)/extension/vector.control"
    [ -f "${pgvector_so}" ] || die "pgvector not installed (${pgvector_so} missing)"
    [ -f "${pgvector_control}" ] || die "pgvector control file missing (${pgvector_control})"
    log "preflight: pgvector found at ${pgvector_so}"

    # Voice recording is optional; warn only.
    if ! command -v ffmpeg >/dev/null 2>&1 || ! command -v ffprobe >/dev/null 2>&1; then
        warn "ffmpeg/ffprobe not on PATH — voice recording will be unavailable"
    fi

    # Layout sanity: this script must live in <repo>/scripts and see package.json.
    [ -f "${PROJECT_ROOT}/package.json" ] || die "run from the Linger repository root"
    [ -d "${PROJECT_ROOT}/apps/teamhub" ] || die "apps/teamhub is missing from this checkout"

    log "preflight: OK"
    printf '\n'
    printf '  node     %s\n' "${node_raw}"
    printf '  pnpm     %s\n' "${pnpm_ver}"
    printf '  go       %s\n' "${go_ver}"
    printf '  postgres %s + pgvector\n' "${pg_ver}"
    printf '\n'
}

# ---------------------------------------------------------------------------
# build
# ---------------------------------------------------------------------------

build_go_binaries() {
    log "build: Go binaries (teamhub, migrate, account)"
    mkdir -p "${RELEASE_PATH}/bin"
    (
        cd "${PROJECT_ROOT}/apps/teamhub"
        CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${RELEASE_PATH}/bin/teamhub" ./cmd/teamhub
        CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${RELEASE_PATH}/bin/migrate" ./cmd/migrate
        CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${RELEASE_PATH}/bin/account" ./cmd/account
    )
    log "build: Go binaries → ${RELEASE_PATH}/bin"
}

build_node_services() {
    log "build: Node Services"
    # Workspace packages serve compiled dist/ exports under the
    # "linger-production" condition the launcher runs with; build them in the
    # order apps/node-services/Dockerfile uses.
    pnpm --filter @linger/wire-contracts build
    pnpm --filter @linger/document-files build
    pnpm --filter @linger/document-model build
    pnpm --filter @linger/knowledge-format build
    pnpm --filter @linger/service-kit build
    pnpm --filter @linger/voice-runtime build
    pnpm --filter @linger/node-services build
    rm -rf "${RELEASE_PATH}/services"
    mkdir -p "${RELEASE_PATH}/services/dist"
    # Node Services locates its prompts and workers from its package directory
    # (src/paths.ts), which is the parent of dist/ — so keep the packaged
    # runtime layout (apps/desktop/scripts/build-native-runtime.mjs): dist/
    # beside prompts/, with node_modules from this checkout so the external
    # packages resolve. A fully relocatable copy is a later trim step.
    cp -a "${PROJECT_ROOT}/apps/node-services/dist/." "${RELEASE_PATH}/services/dist/"
    cp -a "${PROJECT_ROOT}/apps/node-services/prompts" "${RELEASE_PATH}/services/prompts"
    ln -s ../../../apps/node-services/node_modules "${RELEASE_PATH}/services/node_modules"
    cat > "${RELEASE_PATH}/services/package.json" <<'EOF'
{
  "name": "@linger/node-services",
  "private": true,
  "type": "module"
}
EOF
    [ -f "${RELEASE_PATH}/services/dist/main.js" ] \
        || die "Node Services build did not produce services/dist/main.js"
    log "build: Node Services → ${RELEASE_PATH}/services"
}

build_web() {
    log "build: Web assets"
    pnpm --filter @linger/web build
    local web_dist="${PROJECT_ROOT}/apps/web/dist"
    [ -d "${web_dist}" ] || die "Web build did not produce apps/web/dist"
    rm -rf "${RELEASE_PATH}/web"
    mkdir -p "${RELEASE_PATH}/web"
    cp -a "${web_dist}/." "${RELEASE_PATH}/web/"
    log "build: Web → ${RELEASE_PATH}/web"
}

# The host platform the Computer release builds for when
# COMPUTER_RELEASE_TARGETS is unset.
computer_release_target() {
    local os arch
    case "$(uname -s)" in
        Linux) os=linux ;;
        Darwin) os=darwin ;;
        *) die "unsupported host for the Computer release: $(uname -s)" ;;
    esac
    case "$(uname -m)" in
        x86_64) arch=x64 ;;
        aarch64 | arm64) arch=arm64 ;;
        *) die "unsupported host architecture: $(uname -m)" ;;
    esac
    printf '%s-%s' "${os}" "${arch}"
}

# The Agent Service serves this release to "Connect your computer" through
# /install (apps/node-services/src/agent/runner-gateway/install-route.ts).
build_computer_release() {
    log "build: Computer release"
    local targets="${COMPUTER_RELEASE_TARGETS:-$(computer_release_target)}"
    node "${PROJECT_ROOT}/scripts/prepare-local-computer-release.mjs" \
        --targets "${targets}"
    [ -f "${PROJECT_ROOT}/.linger-runtime/computer-release/release.json" ] \
        || die "Computer release build did not produce release.json"
    log "build: Computer release → ${PROJECT_ROOT}/.linger-runtime/computer-release"
}

write_launcher() {
    log "build: writing launcher"
    cat > "${RELEASE_PATH}/linger" <<'LAUNCHER'
#!/usr/bin/env bash
# Start the locally built Linger stack (TeamHub, Node Services, Web).
# Built by scripts/build.sh; run as out/linger/linger.
set -euo pipefail

TREE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Checkout root: out/linger/linger → out/linger → out → repo
REPO_ROOT="$(cd "${TREE_DIR}/../.." && pwd)"
export NODE_ENV="${NODE_ENV:-production}"
# Serve the assembled web/ bundle; static-host.mjs stays in the checkout so its
# workspace imports (sirv, negotiator) resolve.
export LINGER_WEB_ROOT="${LINGER_WEB_ROOT:-${TREE_DIR}/web}"
# Voice stays out of this release (no livekit/ffmpeg payload); an explicit
# NODE_SERVICES_ROLES re-enables it once the voice runtime ships again.
export NODE_SERVICES_ROLES="${NODE_SERVICES_ROLES:-memory,llm-wiki,agent,document}"

# Environment: local defaults first, then the ignored root .env if present.
load_env() {
    local file="$1"
    [ -f "${file}" ] || return 0
    set -a
    # shellcheck disable=SC1090
    . "${file}"
    set +a
}
load_env "${REPO_ROOT}/scripts/local-defaults.env"
load_env "${REPO_ROOT}/.env"

# Node Services resolves a relative COMPUTER_RELEASE_DIR against a root the
# release tree computes differently (src/paths.ts); pin it to the checkout.
case "${COMPUTER_RELEASE_DIR:-}" in
    /*) ;;
    "") COMPUTER_RELEASE_DIR="${REPO_ROOT}/.linger-runtime/computer-release" ;;
    *) COMPUTER_RELEASE_DIR="${REPO_ROOT}/${COMPUTER_RELEASE_DIR}" ;;
esac
export COMPUTER_RELEASE_DIR

PID_FILE="${REPO_ROOT}/.linger-runtime/stack.pids"
PIDS=()
cleanup() {
    local pid
    for pid in "${PIDS[@]:-}"; do
        [ -n "${pid}" ] && kill "${pid}" 2>/dev/null || true
    done
    rm -f "${PID_FILE}"
}
trap cleanup EXIT INT TERM

log() { printf '[linger] %s\n' "$*"; }

log "migrating the TeamHub database"
"${TREE_DIR}/bin/migrate"

# One owner account for this stack, as scripts/prepare-local-owner.mjs creates
# for pnpm dev; the password stays in .linger-runtime/local-owner.json.
OWNER_FILE="${REPO_ROOT}/.linger-runtime/local-owner.json"
if [ -f "${OWNER_FILE}" ]; then
    OWNER_EMAIL="$(OWNER_FILE="${OWNER_FILE}" node -p "JSON.parse(require('node:fs').readFileSync(process.env.OWNER_FILE, 'utf8')).owner_email")"
    OWNER_PASSWORD="$(OWNER_FILE="${OWNER_FILE}" node -p "JSON.parse(require('node:fs').readFileSync(process.env.OWNER_FILE, 'utf8')).owner_password")"
    printf '%s' "${OWNER_PASSWORD}" | "${TREE_DIR}/bin/account" create-owner --email "${OWNER_EMAIL}" --password-stdin
else
    OWNER_EMAIL="${OWNER_EMAIL:-owner@linger.local}"
    OWNER_PASSWORD="$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s' "${OWNER_PASSWORD}" | "${TREE_DIR}/bin/account" create-owner --email "${OWNER_EMAIL}" --password-stdin
    printf '%s' "${OWNER_PASSWORD}" | "${TREE_DIR}/bin/account" set-password --email "${OWNER_EMAIL}" --password-stdin
    mkdir -p "$(dirname "${OWNER_FILE}")"
    printf '{\n  "owner_email": "%s",\n  "owner_password": "%s"\n}\n' "${OWNER_EMAIL}" "${OWNER_PASSWORD}" > "${OWNER_FILE}"
    chmod 600 "${OWNER_FILE}"
    log "owner account ready (password saved in ${OWNER_FILE})"
fi

log "starting TeamHub"
"${TREE_DIR}/bin/teamhub" &
PIDS+=($!)

log "starting Node Services"
node --conditions=linger-production "${TREE_DIR}/services/dist/main.js" &
PIDS+=($!)

log "starting Web on http://localhost:${PORT:-3000}"
# The static host only forwards a path prefix when its upstream is set
# (apps/web/static-host.mjs serviceProxyRoutes), so wire the local services.
PORT="${PORT:-3000}" \
TEAMHUB_BASE_URL="${TEAMHUB_BASE_URL:-http://127.0.0.1:8080}" \
TEAMHUB_NODE_SERVICES_URL="${TEAMHUB_NODE_SERVICES_URL:-http://127.0.0.1:4319}" \
TEAMHUB_DOCUMENT_RUNTIME_URL="${TEAMHUB_DOCUMENT_RUNTIME_URL:-http://127.0.0.1:4321}" \
    node "${REPO_ROOT}/apps/web/static-host.mjs" &
PIDS+=($!)

mkdir -p "$(dirname "${PID_FILE}")"
printf 'teamhub %s\nnode-services %s\nweb %s\nlinger %s\n' \
    "${PIDS[0]}" "${PIDS[1]}" "${PIDS[2]}" "$$" > "${PID_FILE}"

log "stack up (pids: ${PIDS[*]}); Ctrl-C to stop"
wait
LAUNCHER
    chmod +x "${RELEASE_PATH}/linger"
}

write_metadata() {
    mkdir -p "${RELEASE_PATH}/config"
    printf '%s\n' "${VERSION}" > "${RELEASE_PATH}/config/VERSION"
    cat > "${RELEASE_PATH}/package.json" <<EOF
{
  "name": "${RELEASE_NAME}",
  "version": "${VERSION}",
  "private": true
}
EOF
    cat > "${RELEASE_PATH}/config/README.txt" <<EOF
Linger ${VERSION} — locally built release tree (scripts/build.sh)

  ./linger     start TeamHub + Node Services + Web
  bin/         teamhub, migrate, account
  services/    Node Services (needs this checkout's node_modules)
  web/         static Web bundle

Prerequisites at runtime:
  - PostgreSQL 17 with pgvector (TEAMHUB_DATABASE_URL in .env or the environment)
  - Node.js ${NODE_MIN}+
  - pnpm workspace node_modules from the checkout (not yet relocatable)

A fully relocatable package without a checkout is a later trim step.
EOF
}

assemble_release_tree() {
    log "build: assembling ${RELEASE_PATH}"
    mkdir -p "${RELEASE_PATH}"
    write_launcher
    write_metadata
    log "build: done → ${RELEASE_PATH}"
    printf '\n'
    printf '  run:  %s/linger\n' "${RELEASE_PATH}"
    printf '  stop: Ctrl-C in that terminal\n'
    printf '\n'
}

build() {
    preflight
    mkdir -p "${LOG_DIR}"
    log "build: pnpm install --frozen-lockfile"
    pnpm install --frozen-lockfile
    build_go_binaries
    build_node_services
    build_web
    build_computer_release
    assemble_release_tree
}

# ---------------------------------------------------------------------------
# package
# ---------------------------------------------------------------------------

# The relocatable launcher runs a release tree copied anywhere (/opt/linger):
# system Node on PATH, runtime state under XDG state, no checkout paths.
write_relocatable_launcher() {
    local target="$1"
    log "package: writing launcher"
    cat > "${target}" <<'LAUNCHER'
#!/usr/bin/env bash
# Start the Linger stack from a release tree (/opt/linger or anywhere).
# Built by scripts/build.sh package. Needs Node on PATH and PostgreSQL 17
# with pgvector reachable through TEAMHUB_DATABASE_URL.
set -euo pipefail

TREE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
command -v node >/dev/null 2>&1 || {
    echo "[linger] node not found on PATH" >&2
    exit 1
}
export NODE_ENV="${NODE_ENV:-production}"
export LINGER_WEB_ROOT="${LINGER_WEB_ROOT:-${TREE_DIR}/web/dist}"
# Voice stays out of this release (no livekit/ffmpeg payload); an explicit
# NODE_SERVICES_ROLES re-enables it once the voice runtime ships again.
export NODE_SERVICES_ROLES="${NODE_SERVICES_ROLES:-memory,llm-wiki,agent,document}"
export COMPUTER_RELEASE_DIR="${COMPUTER_RELEASE_DIR:-${TREE_DIR}/computer-release}"

load_env() {
    local file="$1"
    [ -f "${file}" ] || return 0
    set -a
    # shellcheck disable=SC1090
    . "${file}"
    set +a
}
load_env "${TREE_DIR}/config/linger.env"

STATE_DIR="${LINGER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/linger}"
mkdir -p "${STATE_DIR}"
# The web host and local-model-host.mjs keep the llama-server state here too.
export LINGER_STATE_DIR="${STATE_DIR}"
PID_FILE="${STATE_DIR}/stack.pids"
PIDS=()
cleanup() {
    local pid
    for pid in "${PIDS[@]:-}"; do
        [ -n "${pid}" ] && kill "${pid}" 2>/dev/null || true
    done
    # The local-model runtime may have started llama-server after boot (a
    # model on a volume that mounted late); stop it too.
    local llama_pid
    llama_pid="$(cat "${STATE_DIR}/llama-server.pid" 2>/dev/null || true)"
    [ -n "${llama_pid}" ] && kill "${llama_pid}" 2>/dev/null || true
    rm -f "${PID_FILE}"
}
trap cleanup EXIT INT TERM

log() { printf '[linger] %s\n' "$*"; }

# One per-installation identity key: marks this stack as a local installation,
# which keeps Sessions signed in and lets the browser on this computer sign in
# as the owner without the owner's password. Written once, so it stays this
# installation's across restarts; an explicit TEAMHUB_LOCAL_IDENTITY_KEY wins.
if [ -z "${TEAMHUB_LOCAL_IDENTITY_KEY:-}" ]; then
    KEY_FILE="${STATE_DIR}/local-identity.key"
    if [ -s "${KEY_FILE}" ]; then
        TEAMHUB_LOCAL_IDENTITY_KEY="$(cat "${KEY_FILE}")"
    else
        TEAMHUB_LOCAL_IDENTITY_KEY="$(node -e 'process.stdout.write(require("node:crypto").randomBytes(32).toString("base64"))')"
        printf '%s' "${TEAMHUB_LOCAL_IDENTITY_KEY}" > "${KEY_FILE}"
        chmod 600 "${KEY_FILE}"
        log "local installation identity written to ${KEY_FILE}"
    fi
fi
export TEAMHUB_LOCAL_IDENTITY_KEY

# The desktop/dock icon starts this with no shell environment of its own: the
# deployment's database address lives in config/linger.env, which the image
# bake writes. Say so rather than letting migrate fail on the missing value.
if [ -z "${TEAMHUB_DATABASE_URL:-}" ]; then
    echo "[linger] TEAMHUB_DATABASE_URL is not set; write it to ${TREE_DIR}/config/linger.env" >&2
    exit 1
fi

log "migrating the TeamHub database"
"${TREE_DIR}/bin/migrate"

# One owner account for this stack; the password stays in the state directory.
OWNER_FILE="${STATE_DIR}/local-owner.json"
if [ -f "${OWNER_FILE}" ]; then
    OWNER_EMAIL="$(OWNER_FILE="${OWNER_FILE}" node -p "JSON.parse(require('node:fs').readFileSync(process.env.OWNER_FILE, 'utf8')).owner_email")"
    OWNER_PASSWORD="$(OWNER_FILE="${OWNER_FILE}" node -p "JSON.parse(require('node:fs').readFileSync(process.env.OWNER_FILE, 'utf8')).owner_password")"
    printf '%s' "${OWNER_PASSWORD}" | "${TREE_DIR}/bin/account" create-owner --email "${OWNER_EMAIL}" --password-stdin
else
    OWNER_EMAIL="${OWNER_EMAIL:-owner@linger.local}"
    OWNER_PASSWORD="$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s' "${OWNER_PASSWORD}" | "${TREE_DIR}/bin/account" create-owner --email "${OWNER_EMAIL}" --password-stdin
    printf '%s' "${OWNER_PASSWORD}" | "${TREE_DIR}/bin/account" set-password --email "${OWNER_EMAIL}" --password-stdin
    printf '{\n  "owner_email": "%s",\n  "owner_password": "%s"\n}\n' "${OWNER_EMAIL}" "${OWNER_PASSWORD}" > "${OWNER_FILE}"
    chmod 600 "${OWNER_FILE}"
    log "owner account ready (password saved in ${OWNER_FILE})"
fi

log "starting TeamHub"
"${TREE_DIR}/bin/teamhub" &
PIDS+=($!)

log "starting Node Services"
node "${TREE_DIR}/services/dist/main.js" &
PIDS+=($!)

log "starting Web on http://localhost:${PORT:-3000}"
PORT="${PORT:-3000}" \
TEAMHUB_BASE_URL="${TEAMHUB_BASE_URL:-http://127.0.0.1:8080}" \
TEAMHUB_NODE_SERVICES_URL="${TEAMHUB_NODE_SERVICES_URL:-http://127.0.0.1:4319}" \
TEAMHUB_DOCUMENT_RUNTIME_URL="${TEAMHUB_DOCUMENT_RUNTIME_URL:-http://127.0.0.1:4321}" \
    node "${TREE_DIR}/web/static-host.mjs" &
PIDS+=($!)

# The bundled llama.cpp runtime starts only with a resolvable model: the one
# Settings › Models last chose, an explicit LINGER_LLAMA_MODEL path (the user's
# own .gguf), else the single llm/*.gguf beside this tree. The local-model
# runtime owns the model file and the launch settings, so the stack at boot and
# the Settings entry start the same server. No model = skip: the stack still
# runs and the product's model flow supplies one later. A user's own running
# server (a BYOK endpoint) is never spawned here — that is their process.
LLAMA_PID=""
if node "${TREE_DIR}/web/local-model-host-cli.mjs" ensure; then
    LLAMA_PID="$(cat "${STATE_DIR}/llama-server.pid" 2>/dev/null || true)"
    if [ -n "${LLAMA_PID}" ]; then PIDS+=("${LLAMA_PID}"); fi
else
    log "llama-server did not start; see ${STATE_DIR}/llama-server.log"
fi

# Connect this machine's Local Computer: install it from computer-release/,
# pair it with this stack, and start it. This stands in for onboarding's first
# two steps (curl|bash install + command-line login), so a first run lands the
# user in the product with the computer connected. Failure is never fatal: the
# web UI's Connect-your-computer flow still works.
if [ -f "${TREE_DIR}/connect-local-computer.mjs" ]; then
    log "connecting this computer"
    if command -v curl >/dev/null 2>&1; then
        for ((attempt = 0; attempt < 30; attempt++)); do
            curl -fsS "${TEAMHUB_BASE_URL:-http://127.0.0.1:8080}/healthz" >/dev/null 2>&1 && break
            sleep 1
        done
    fi
    LINGER_STATE_DIR="${STATE_DIR}" \
        TEAMHUB_BASE_URL="${TEAMHUB_BASE_URL:-http://127.0.0.1:8080}" \
        node "${TREE_DIR}/connect-local-computer.mjs" \
        || log "could not connect this computer; connect it from the web UI"
fi

mkdir -p "$(dirname "${PID_FILE}")"
{
    printf 'teamhub %s\nnode-services %s\nweb %s\n' "${PIDS[0]}" "${PIDS[1]}" "${PIDS[2]}"
    if [ -n "${LLAMA_PID}" ]; then printf 'llama-server %s\n' "${LLAMA_PID}"; fi
    printf 'linger %s\n' "$$"
} > "${PID_FILE}"

log "stack up (pids: ${PIDS[*]}); Ctrl-C to stop"
wait
LAUNCHER
    chmod +x "${target}"
}

# The desktop/dock icon runs this by absolute path: start the stack if it is
# not up (the tree's linger launcher owns the conditional llama-server), then
# open the browser. Repeated runs only reopen the browser.
write_browser_launcher() {
    local target="$1"
    log "package: writing browser launcher"
    cat > "${target}" <<'BROWSER_LAUNCHER'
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
BROWSER_LAUNCHER
    chmod +x "${target}"
}

# kan-linux serves this OS only. The deps part's pinned Node runtime exists to
# install the Computer daemon on machines that ship no Node; this OS already
# provides one, so the package swaps it for a launcher that runs the system
# binary and rewrites the content-addressed part and its release.json entry.
# Every consumer resolves Node through runtime/bin/node, so keeping a
# regular executable there leaves the bundle layout and its integrity checks
# untouched.
replace_bundled_node_runtime() {
    local release_dir="$1"
    local files_dir="${release_dir}/files"
    local deps work middle hash size name
    deps="$(find "${files_dir}" -maxdepth 1 -name 'deps-*.tar.gz' | head -1)"
    [ -n "${deps}" ] || return 0
    log "package: replacing the bundled Node runtime in $(basename "${deps}")"
    work="$(mktemp -d)"
    tar -xzf "${deps}" -C "${work}"
    rm -rf "${work}/runtime"
    mkdir -p "${work}/runtime/bin"
    cat > "${work}/runtime/bin/node" <<'NODE_LAUNCHER'
#!/bin/sh
# This package bundles no Node.js runtime; run the operating system's node.
# Set LINGER_NODE to point at a specific binary.
if [ -n "${LINGER_NODE:-}" ]; then
  exec "$LINGER_NODE" "$@"
fi
if [ -x /opt/node/bin/node ]; then
  exec /opt/node/bin/node "$@"
fi
if command -v node >/dev/null 2>&1; then
  exec node "$@"
fi
echo 'Linger needs Node.js on PATH, or LINGER_NODE set to a node binary. This package bundles none.' >&2
exit 127
NODE_LAUNCHER
    chmod 755 "${work}/runtime/bin/node"
    printf '%s\n' \
        'This package bundles no Node.js runtime; runtime/bin/node runs the operating system node.' \
        'Node.js is distributed separately by its upstream under the MIT license.' \
        > "${work}/runtime/LICENSE"
    rm -f "${deps}"
    local repack="${work}.tar.gz"
    tar -czf "${repack}" -C "${work}" .
    hash="$(sha256sum "${repack}" | awk '{print $1}')"
    size="$(stat -c%s "${repack}")"
    middle="$(basename "${deps}")"
    middle="${middle#deps-}"
    middle="${middle%-*.tar.gz}"
    name="deps-${middle}-${hash}.tar.gz"
    mv "${repack}" "${files_dir}/${name}"
    rm -rf "${work}"
    DEPS_FILE="${name}" DEPS_SHA="${hash}" DEPS_SIZE="${size}" \
        RELEASE_JSON="${release_dir}/release.json" node <<'NODE'
const fs = require("node:fs");
const file = process.env.RELEASE_JSON;
const manifest = JSON.parse(fs.readFileSync(file, "utf8"));
for (const target of Object.values(manifest.targets ?? {})) {
    if (!target.deps) continue;
    target.deps = {
        file: process.env.DEPS_FILE,
        sha256: process.env.DEPS_SHA,
        size: Number(process.env.DEPS_SIZE),
    };
}
fs.writeFileSync(file, `${JSON.stringify(manifest, null, 2)}\n`);
NODE
}

# The managed local-inference runtime — llama-server plus every non-system
# shared library it resolves — is staged from the neighboring ggml-hexagon
# x86-64 engine build (its scripts/build-run-ggmlvulkan-x86-linux.sh). The
# binary must be that $ORIGIN-RPATH build so the bundled libs load from beside
# it; the old /opt/kan-agent copy bakes an absolute build-tree RPATH and must
# never be staged. Convention over configuration (the kan-agent line):
#   KAN_GGMLHEXAGON_PATH  engine checkout (default: ../ggml-hexagon sibling,
#                         then ./ggml-hexagon inside this tree)
#   KAN_GGMLHEXAGON_BIN   engine bin dir (default: <checkout>/out/ggmlvulkan-x86-linux/bin)
#   KAN_VULKAN_LIB        dir with libvulkan.so.1 (default: /opt/vulkan/lib,
#                         then the engine build's prebuilts/Vulkan_SDK)
# Only the Vulkan loader is bundled; GPU driver ICDs stay system-provided.
resolve_llama_runtime() {
    if [ -n "${KAN_GGMLHEXAGON_PATH:-}" ]; then
        GGMLHEXAGON_PATH="${KAN_GGMLHEXAGON_PATH}"
    elif [ -d "${PROJECT_ROOT}/../ggml-hexagon" ]; then
        GGMLHEXAGON_PATH="${PROJECT_ROOT}/../ggml-hexagon"
    else
        GGMLHEXAGON_PATH="${PROJECT_ROOT}/ggml-hexagon"
    fi
    GGMLHEXAGON_BIN="${KAN_GGMLHEXAGON_BIN:-${GGMLHEXAGON_PATH}/out/ggmlvulkan-x86-linux/bin}"
    if [ -n "${KAN_VULKAN_LIB:-}" ]; then
        VULKAN_SDK_LIB="${KAN_VULKAN_LIB}"
    elif [ -f /opt/vulkan/lib/libvulkan.so.1 ]; then
        VULKAN_SDK_LIB=/opt/vulkan/lib
    else
        VULKAN_SDK_LIB="$(ls -d "${GGMLHEXAGON_PATH}"/prebuilts/Vulkan_SDK/*/x86_64/lib 2>/dev/null | head -1 || true)"
    fi
}

# check_llama_runtime rejects any engine that is not the $ORIGIN-RPATH build:
# an absolute RPATH makes the staged binary load the build tree's libs instead
# of the bundled ones (the /opt/kan-agent defect).
check_llama_runtime() {
    command -v readelf >/dev/null 2>&1 \
        || die "missing 'readelf' (binutils) — needed to verify the llama-server runtime"
    command -v ldd >/dev/null 2>&1 \
        || die "missing 'ldd' — needed to collect the llama-server runtime libraries"
    [ -x "${GGMLHEXAGON_BIN}/llama-server" ] \
        || die "llama-server not found at ${GGMLHEXAGON_BIN}
Build the ggml-hexagon x86-64 engine first (any of these layouts works):
  git clone https://github.com/kan-linux/ggml-hexagon ../ggml-hexagon   # next to this repo, or
  git clone https://github.com/kan-linux/ggml-hexagon ggml-hexagon     # inside this repo's root
  then: cd <ggml-hexagon> && ./scripts/build-run-ggmlvulkan-x86-linux.sh build
(or point KAN_GGMLHEXAGON_PATH / KAN_GGMLHEXAGON_BIN at an existing checkout)"
    [ -n "${VULKAN_SDK_LIB}" ] && [ -f "${VULKAN_SDK_LIB}/libvulkan.so.1" ] \
        || die "libvulkan.so.1 not found (looked at KAN_VULKAN_LIB, /opt/vulkan/lib, ${GGMLHEXAGON_PATH}/prebuilts/Vulkan_SDK)"
    local rpath
    rpath="$(readelf -d "${GGMLHEXAGON_BIN}/llama-server" \
        | sed -n 's/.*R\(UN\)\{0,1\}PATH[^[]*\[\(.*\)\].*/\2/p')"
    [ "${rpath}" = '$ORIGIN' ] \
        || die "llama-server at ${GGMLHEXAGON_BIN} has RPATH '${rpath:-<none>}' instead of a lone \$ORIGIN
Rebuild it with the \$ORIGIN fix (ggml-hexagon scripts/build-run-ggmlvulkan-x86-linux.sh);
never stage the old /opt/kan-agent/bin/llama-server (its RPATH is a stale absolute build path)"
}

# Copy one shared library into the staging dir under the name the loader looks
# for, then recurse into its own dependencies. System libraries (libc,
# libstdc++, ...) stay system-provided; everything resolved through the engine
# and Vulkan trees is bundled beside the binary where $ORIGIN finds it.
collect_runtime_deps() {
    local target="$1" dest_dir="$2"
    local line needed resolved dest lib_path

    lib_path="${dest_dir}:${GGMLHEXAGON_BIN}"
    [ -n "${VULKAN_SDK_LIB}" ] && lib_path="${lib_path}:${VULKAN_SDK_LIB}"
    while IFS= read -r line; do
        case "${line}" in
            *"not found"*)
                die "missing shared library dependency of ${target}: ${line}"
                ;;
            *"=>"*)
                ;;
            *)
                # interpreter (ld-linux) and linux-vdso lines carry no path
                continue
                ;;
        esac
        needed="$(printf '%s' "${line%%=>*}" | tr -d ' \t')"
        resolved="$(printf '%s' "${line#*=>}" | tr -d ' \t' | sed 's/(0x.*$//')"
        [ -n "${needed}" ] && [ -n "${resolved}" ] || continue
        case "${resolved}" in
            /lib/*|/lib64/*|/usr/lib/*|/usr/lib64/*)
                continue
                ;;
        esac
        dest="${dest_dir}/${needed}"
        [ -e "${dest}" ] && continue
        cp -L "${resolved}" "${dest}"
        log "package: bundled ${needed}"
        collect_runtime_deps "${dest}" "${dest_dir}"
    done < <(LD_LIBRARY_PATH="${lib_path}" ldd "${target}")
}

# stage_llama_runtime stages the bundled llama.cpp tools flat into the release
# tree's bin/ and proves self-containment: with no library path at all, $ORIGIN
# must resolve every bundled lib from beside the binaries and each tool must
# run. llama-server is the managed local-inference runtime; llama-cli,
# llama-completion, llama-bench, llama-mtmd-cli and llama-gguf-split ship
# beside it so the OS has llama.cpp built in.
stage_llama_runtime() {
    local pkg_tree="$1"
    local bin_dir="${pkg_tree}/bin"
    local tools=(llama-server llama-cli llama-completion llama-bench
        llama-mtmd-cli llama-gguf-split)
    local tool ver missing vulkan_src

    resolve_llama_runtime
    check_llama_runtime

    for tool in "${tools[@]}"; do
        cp -L "${GGMLHEXAGON_BIN}/${tool}" "${bin_dir}/"
        log "package: collecting ${tool} runtime libraries from ${GGMLHEXAGON_BIN}"
        collect_runtime_deps "${bin_dir}/${tool}" "${bin_dir}"
    done
    [ -e "${bin_dir}/libvulkan.so.1" ] \
        || die "libvulkan.so.1 was not bundled; the tree would depend on a system Vulkan loader"

    for tool in "${tools[@]}"; do
        ver="$(env -i "${bin_dir}/${tool}" --version 2>&1 | head -1 || true)"
        log "package: bundled ${tool} ${ver}"
        env -i "${bin_dir}/${tool}" --version >/dev/null 2>&1 \
            || die "${tool} does not run standalone from ${bin_dir}"
        missing="$(env -i ldd "${bin_dir}/${tool}" | grep -c 'not found' || true)"
        [ "${missing}" = "0" ] \
            || die "ldd reports ${missing} unresolved libraries for ${tool}"
    done
    vulkan_src="$(env -i ldd "${bin_dir}/llama-server" | awk '$1 == "libvulkan.so.1" {print $3}')"
    case "${vulkan_src}" in
        "${bin_dir}/"*) ;;
        *) die "libvulkan.so.1 resolves to ${vulkan_src:-<nothing>} instead of the bundle" ;;
    esac
}

package_release() {
    local pkg_parent="${PACKAGE_TREE%/*}"
    local pkg_name="${PACKAGE_TREE##*/}"
    local pkg_tree="${PACKAGE_TREE}"
    local computer_release="${PROJECT_ROOT}/.linger-runtime/computer-release"

    [ -x "${RELEASE_PATH}/bin/teamhub" ] \
        || die "no build tree at ${RELEASE_PATH}; run scripts/build.sh build first"
    [ -d "${PROJECT_ROOT}/apps/web/dist" ] \
        || die "no Web build at apps/web/dist; run scripts/build.sh build first"
    [ -f "${computer_release}/release.json" ] \
        || die "no Computer release in ${computer_release}; run scripts/build.sh build first"
    # package-runtime.mjs spawns pnpm; without this the verb fails on hosts
    # where pnpm exists but is off PATH (fresh OS, npm global prefix not linked).
    ensure_pnpm

    log "package: assembling ${pkg_tree}"
    rm -rf "${pkg_parent}"
    mkdir -p "${pkg_tree}/bin" "${pkg_tree}/web" "${pkg_tree}/config" "${pkg_tree}/llm"

    cp -a "${RELEASE_PATH}/bin/." "${pkg_tree}/bin/"

    log "package: managed llama-server runtime (ggml-hexagon x86-64)"
    stage_llama_runtime "${pkg_tree}"

    log "package: Web (static bundle + bundled static host)"
    mkdir -p "${pkg_tree}/web/dist"
    cp -a "${PROJECT_ROOT}/apps/web/dist/." "${pkg_tree}/web/dist/"
    "${PROJECT_ROOT}/apps/web/node_modules/.bin/esbuild" --bundle --platform=node \
        --format=esm --target=node26 \
        --outfile="${pkg_tree}/web/static-host.mjs" \
        "${PROJECT_ROOT}/apps/web/static-host.mjs"
    # The launcher starts llama-server through this runtime, unbundled.
    cp -a "${PROJECT_ROOT}/apps/web/local-model-host.mjs" "${pkg_tree}/web/local-model-host.mjs"
    cp -a "${PROJECT_ROOT}/apps/web/local-model-host-cli.mjs" "${pkg_tree}/web/local-model-host-cli.mjs"

    log "package: Node Services runtime (bundles + pruned externals)"
    node "${PROJECT_ROOT}/scripts/package-runtime.mjs" \
        "${PROJECT_ROOT}" "${pkg_tree}/services"

    log "package: Computer release"
    cp -a "${computer_release}" "${pkg_tree}/computer-release"
    replace_bundled_node_runtime "${pkg_tree}/computer-release"
    cp -a "${PROJECT_ROOT}/scripts/connect-local-computer.mjs" "${pkg_tree}/connect-local-computer.mjs"
    cp -a "${PROJECT_ROOT}/scripts/deploy.sh" "${pkg_tree}/deploy.sh"
    chmod +x "${pkg_tree}/deploy.sh"

    printf '%s\n' "${VERSION}" > "${pkg_tree}/config/VERSION"
    cat > "${pkg_tree}/config/README.txt" <<EOF
Linger ${VERSION} — release tree (scripts/build.sh package)

  ./deploy.sh  prepare this tree to run: writes config/linger.env from
               --database-url (or TEAMHUB_DATABASE_URL) and checks that the
               PostgreSQL it names is reachable. The image bake does this for
               /opt/linger; run it once for a tree copied in by hand.
  ./linger     start TeamHub + Node Services + Web (needs Node on PATH);
               also starts the bundled llama-server on the model Settings ›
               Models chose (else LINGER_LLAMA_MODEL, else the single
               llm/*.gguf), and installs, pairs, and starts this machine's
               Local Computer (see connect-local-computer.mjs)
  ./linger-browser-launcher.sh
               desktop/dock entry: ./linger if the stack is down, then open
               the browser at http://localhost:3000
  connect-local-computer.mjs
               install + pair + start this machine's Local Computer, so the
               web UI opens with the computer connected; run it by hand to
               redo that (idempotent)
  bin/         teamhub, migrate, account (stripped) and the bundled
               llama.cpp tools — llama-server (managed runtime), llama-cli,
               llama-completion, llama-bench, llama-mtmd-cli,
               llama-gguf-split — each with its non-system .so
               (\$ORIGIN RPATH; run with no library path)
  llm/         model dir: place exactly one .gguf here to have ./linger run
               it, or point Settings › Models at one anywhere on this machine
               (models are never bundled; too big for the image)
  services/    Node Services bundles + production externals (no voice)
  web/         static Web bundle + bundled static host
  computer-release/  /install payload (daemon + computer tools; no pinned Node)
  config/      VERSION, this note, optional linger.env
  LICENSE, NOTICE         Linger's license and notices (upstream, verbatim)
  LICENSE.llama.cpp       the bundled llama.cpp runtime's license (MIT)
  linger.png              the logo (deploy.sh installs it as the linger icon)

Runtime requirements:
  - Node.js on PATH (kan-linux ships it; this package bundles none)
  - PostgreSQL 17 with pgvector (TEAMHUB_DATABASE_URL in config/linger.env
    or the environment)
  - No Electron shell, no voice runtime, no bundled PostgreSQL or Node.

kan-linux install layout: copy this tree to /opt/linger and link
/usr/local/bin/linger to /opt/linger/linger.
EOF
    write_relocatable_launcher "${pkg_tree}/linger"
    write_browser_launcher "${pkg_tree}/linger-browser-launcher.sh"
    cp -a "${PROJECT_ROOT}/scripts/linger-browser-launcher-for-release.sh" "${pkg_tree}/linger-browser-launcher.sh"
    cp -a "${PROJECT_ROOT}/scripts/linger-browser-stop-for-release.sh" "${pkg_tree}/linger-browser-stop.sh"
    cat > "${pkg_tree}/llm/README.txt" <<EOF
Place exactly one .gguf model here and ./linger starts llama-server with it,
or point Settings › Models at a .gguf anywhere on this machine — that is the
usual way in. No model = no llama-server (the stack still runs);
LINGER_LLAMA_MODEL=<path> points at one and overrides both. Models are never
bundled: too big for the image, and users may bring their own.
EOF

    # Compliance: the release carries Linger's LICENSE/NOTICE verbatim plus the
    # llama.cpp runtime's LICENSE (the binaries staged from ggml-hexagon) and
    # the logo (whose removal the license forbids). Licenses of the two
    # projects' own dependencies stay with those projects.
    log "package: licenses and logo"
    resolve_llama_runtime
    cp "${PROJECT_ROOT}/LICENSE" "${pkg_tree}/LICENSE"
    cp "${PROJECT_ROOT}/NOTICE" "${pkg_tree}/NOTICE"
    cp "${PROJECT_ROOT}/assets/linger.png" "${pkg_tree}/linger.png"
    cp "${GGMLHEXAGON_PATH}/LICENSE" "${pkg_tree}/LICENSE.llama.cpp"

    local tarball="${OUT_DIR}/${pkg_name}.tar.gz"
    log "package: tarball ${tarball}"
    tar -czf "${tarball}" -C "${pkg_parent}" "${pkg_name}"

    log "package: done"
    du -sh "${pkg_tree}" "${pkg_tree}"/* "${tarball}"
}

clean() {
    rm -rf "${OUT_DIR}"
    log "clean: removed ${OUT_DIR}"
}

# ---------------------------------------------------------------------------
# run / stop
# ---------------------------------------------------------------------------

load_env() {
    local file="$1"
    [ -f "${file}" ] || return 0
    set -a
    # shellcheck disable=SC1090
    . "${file}"
    set +a
}

# ensure_database provisions the PostgreSQL that TEAMHUB_DATABASE_URL names the
# way docs/local-postgresql.md does: a user-space cluster in ~/.local/pgsql
# with the role, database and pgvector extension it needs. Anything already
# reachable and provisioned is left alone.
ensure_database() {
    local url="${TEAMHUB_DATABASE_URL:?TEAMHUB_DATABASE_URL is required}"
    local db_user db_password db_name db_host db_port redacted
    db_user="$(U="${url}" node -p "decodeURIComponent(new URL(process.env.U).username)")"
    db_password="$(U="${url}" node -p "decodeURIComponent(new URL(process.env.U).password)")"
    db_name="$(U="${url}" node -p "decodeURIComponent(new URL(process.env.U).pathname.slice(1))")"
    db_host="$(U="${url}" node -p "new URL(process.env.U).hostname")"
    db_port="$(U="${url}" node -p "new URL(process.env.U).port || '5432'")"
    [ -n "${db_name}" ] || die "TEAMHUB_DATABASE_URL names no database"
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
        localhost|127.0.0.1|::1) ;;
        *) die "cannot reach ${redacted}; start that PostgreSQL or fix TEAMHUB_DATABASE_URL" ;;
    esac

    local pgdata="${HOME}/.local/pgsql/data"
    if [ ! -d "${pgdata}" ]; then
        log "database: creating the local PostgreSQL cluster in ${pgdata}"
        initdb -D "${pgdata}" --encoding=UTF8 --locale=C
    fi
    if ! pg_isready -h 127.0.0.1 -p "${db_port}" -q; then
        log "database: starting PostgreSQL"
        pg_ctl -D "${pgdata}" -l "${HOME}/.local/pgsql/server.log" start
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

run_stack() {
    [ -x "${RELEASE_PATH}/linger" ] \
        || die "no release tree at ${RELEASE_PATH}; run scripts/build.sh build first"
    load_env "${PROJECT_ROOT}/scripts/local-defaults.env"
    load_env "${PROJECT_ROOT}/.env"
    ensure_database
    # The stack starts as a background job so the Local Computer daemon can
    # come up against it (its start waits for the gateway to confirm the
    # connection, which the stack provides); wait keeps the verb in the
    # foreground. stop_stack still owns teardown.
    "${RELEASE_PATH}/linger" &
    local linger_pid=$!
    start_local_computer
    wait "${linger_pid}"
}

# stop_stack stops the stack run started, the local Computer daemon the
# /install route enrolled for this web origin, and the local PostgreSQL
# cluster ensure_database manages (docs/local-postgresql.md). A PostgreSQL
# named by TEAMHUB_DATABASE_URL outside this machine keeps running.
stop_stack() {
    load_env "${PROJECT_ROOT}/scripts/local-defaults.env"
    load_env "${PROJECT_ROOT}/.env"
    stop_stack_processes
    stop_local_computer
    stop_local_database
}

# stop_stack_processes stops the PIDs out/linger/linger records in
# .linger-runtime/stack.pids.
stop_stack_processes() {
    local pid_file="${PROJECT_ROOT}/.linger-runtime/stack.pids"
    if [ ! -f "${pid_file}" ]; then
        log "no running stack recorded in ${pid_file}"
        return 0
    fi
    local name pid cmd entry i pending
    local victims=()
    while read -r name pid; do
        [ -n "${pid:-}" ] || continue
        cmd="$(ps -p "${pid}" -o args= 2>/dev/null || true)"
        if [ -z "${cmd}" ]; then
            log "stack: ${name} (${pid}) already exited"
            continue
        fi
        # Only signal PIDs still running our stack, so a reused PID cannot
        # take the fall for a dead process.
        case "${cmd}" in
            *out/linger* | *static-host.mjs*)
                victims+=("${name} ${pid}")
                ;;
            *)
                log "stack: pid ${pid} no longer runs ${name}; skipping"
                ;;
        esac
    done < "${pid_file}"
    if [ ${#victims[@]} -eq 0 ]; then
        rm -f "${pid_file}"
        log "stack stopped"
        return 0
    fi
    for entry in "${victims[@]}"; do
        kill "${entry##* }" 2>/dev/null || true
    done
    for ((i = 0; i < 50; i += 1)); do
        pending=0
        for entry in "${victims[@]}"; do
            if kill -0 "${entry##* }" 2>/dev/null; then
                pending=1
            fi
        done
        if [ "${pending}" -eq 0 ]; then
            break
        fi
        sleep 0.1
    done
    for entry in "${victims[@]}"; do
        if kill -0 "${entry##* }" 2>/dev/null; then
            log "stack: ${entry%% *} (${entry##* }) ignored SIGTERM; sending SIGKILL"
            kill -KILL "${entry##* }" 2>/dev/null || true
        fi
    done
    rm -f "${pid_file}"
    log "stack stopped"
}

# stop_local_computer stops the Computer daemon the /install route enrolled
# for this stack's web origin. The CLI takes the installation's name, so
# match the web-origin each installation recorded instead of guessing it.
# Loaded local models and voice sidecars stop with it, as the Desktop does
# on quit.
# start_local_computer starts the local Computer daemon stop_local_computer
# stops: the one the /install route enrolled for this web origin. Starting an
# already-running daemon is a no-op, and a missing one is left to the web UI's
# Connect-your-computer flow.
start_local_computer() {
    local root cli found=0
    for root in "${HOME}/.local/share/linger/computers"/*; do
        [ -d "${root}" ] || continue
        [ "$(cat "${root}/web-origin" 2>/dev/null)" = "${WEB_PUBLIC_ORIGIN:-}" ] \
            || continue
        cli="${HOME}/.local/bin/linger-computer-$(basename "${root}")"
        if [ -x "${cli}" ]; then
            log "computer: starting $(basename "${root}")"
            "${cli}" daemon start
            found=1
        fi
    done
    if [ "${found}" -eq 0 ]; then
        log "computer: no local Computer daemon for ${WEB_PUBLIC_ORIGIN:-this stack} (connect one from the web UI)"
    fi
}

stop_local_computer() {
    local root cli found=0
    for root in "${HOME}/.local/share/linger/computers"/*; do
        [ -d "${root}" ] || continue
        [ "$(cat "${root}/web-origin" 2>/dev/null)" = "${WEB_PUBLIC_ORIGIN:-}" ] \
            || continue
        cli="${HOME}/.local/bin/linger-computer-$(basename "${root}")"
        if [ -x "${cli}" ]; then
            log "computer: stopping $(basename "${root}") (with local models)"
            "${cli}" daemon stop --stop-models
            found=1
        fi
    done
    if [ "${found}" -eq 0 ]; then
        log "computer: no local Computer daemon for ${WEB_PUBLIC_ORIGIN:-this stack}"
        return 0
    fi
    log "computer: scripts/build.sh run starts it again"
}

# stop_local_database stops the user-space cluster in ~/.local/pgsql when the
# configured database is on this machine; it is the cluster run starts and
# stops as part of the stack.
stop_local_database() {
    local db_host pgdata="${HOME}/.local/pgsql/data"
    db_host="$(U="${TEAMHUB_DATABASE_URL:-}" node -p \
        "new URL(process.env.U).hostname" 2>/dev/null || true)"
    case "${db_host}" in
        localhost | 127.0.0.1 | ::1 | "") ;;
        *)
            log "database: TEAMHUB_DATABASE_URL is not this machine's; leaving it running"
            return 0
            ;;
    esac
    if [ ! -d "${pgdata}" ]; then
        log "database: no local cluster in ${pgdata}; nothing to stop"
        return 0
    fi
    if ! pg_ctl -D "${pgdata}" status >/dev/null 2>&1; then
        log "database: not running"
        return 0
    fi
    log "database: stopping PostgreSQL"
    pg_ctl -D "${pgdata}" stop
}

# package_run starts the release tree the way the image will: its relocatable
# launcher (own migrate, owner account, teamhub, Node Services, Web) against
# the database TEAMHUB_DATABASE_URL names. package_stop tears it down. The
# development-tree run/stop verbs are deliberately untouched.
package_run() {
    [ -x "${PACKAGE_TREE}/linger" ] \
        || die "no release package at ${PACKAGE_TREE}; run scripts/build.sh package first"
    load_env "${PROJECT_ROOT}/scripts/local-defaults.env"
    load_env "${PROJECT_ROOT}/.env"
    ensure_database

    local pid_file="${PACKAGE_STATE_DIR}/stack.pids"
    if [ -f "${pid_file}" ]; then
        local name pid stale=0
        while read -r name pid; do
            [ -n "${pid:-}" ] || continue
            if kill -0 "${pid}" 2>/dev/null; then
                die "package stack already running (${name} ${pid}); run scripts/build.sh package_stop first"
            fi
            stale=1
        done < "${pid_file}"
        [ "${stale}" = "1" ] && rm -f "${pid_file}"
    fi

    mkdir -p "${PACKAGE_STATE_DIR}"
    export LINGER_STATE_DIR="${PACKAGE_STATE_DIR}"
    log "package: starting ${PACKAGE_TREE}/linger (state in ${PACKAGE_STATE_DIR})"
    "${PACKAGE_TREE}/linger" &
    local linger_pid=$!
    wait "${linger_pid}"
}

# package_stop stops the stack package_run started: SIGTERM every PID the
# launcher recorded, wait, SIGKILL stragglers, remove the pid file, then stop
# the local database. Only PIDs whose command still runs this package tree
# take the fall, so a reused PID cannot.
package_stop() {
    load_env "${PROJECT_ROOT}/scripts/local-defaults.env"
    load_env "${PROJECT_ROOT}/.env"
    local pid_file="${PACKAGE_STATE_DIR}/stack.pids"
    if [ ! -f "${pid_file}" ]; then
        log "no running package stack recorded in ${pid_file}"
        stop_local_database
        return 0
    fi
    local name pid cmd entry i pending
    local victims=()
    while read -r name pid; do
        [ -n "${pid:-}" ] || continue
        cmd="$(ps -p "${pid}" -o args= 2>/dev/null || true)"
        if [ -z "${cmd}" ]; then
            log "package: ${name} (${pid}) already exited"
            continue
        fi
        case "${cmd}" in
            *"${PACKAGE_TREE}"*)
                victims+=("${name} ${pid}")
                ;;
            *)
                log "package: pid ${pid} no longer runs ${name}; skipping"
                ;;
        esac
    done < "${pid_file}"
    if [ ${#victims[@]} -eq 0 ]; then
        rm -f "${pid_file}"
        log "package stack stopped"
        stop_local_database
        return 0
    fi
    for entry in "${victims[@]}"; do
        kill "${entry##* }" 2>/dev/null || true
    done
    for ((i = 0; i < 50; i += 1)); do
        pending=0
        for entry in "${victims[@]}"; do
            if kill -0 "${entry##* }" 2>/dev/null; then
                pending=1
            fi
        done
        if [ "${pending}" -eq 0 ]; then
            break
        fi
        sleep 0.1
    done
    for entry in "${victims[@]}"; do
        if kill -0 "${entry##* }" 2>/dev/null; then
            log "package: ${entry%% *} (${entry##* }) ignored SIGTERM; sending SIGKILL"
            kill -KILL "${entry##* }" 2>/dev/null || true
        fi
    done
    rm -f "${pid_file}"
    log "package stack stopped"
    stop_local_database
}

# ---------------------------------------------------------------------------
# usage
# ---------------------------------------------------------------------------

show_usage() {
    cat <<EOF

Usage: scripts/build.sh <verb>

  preflight   check host prerequisites (Node, pnpm, Go, PostgreSQL 17+pgvector)
  build       preflight + pnpm install + compile + Computer release + out/linger/
  package     build the relocatable release tree
              out/package/Linger-<version>-for-kanlinux and its tarball
  package_run ensure the local database, then start that release tree
              (its relocatable linger launcher, state in .linger-runtime/package)
  package_stop stop the release tree package_run started and the local database
  run         ensure the local database, then start the out/linger stack
  stop        stop the stack run started and the local database
  clean       remove out/
  help        show this help

Development tree (out/linger/):
  linger          start the local stack (TeamHub, Node Services, Web)
  bin/            teamhub, migrate, account
  services/       Node Services (dist/, prompts/, this checkout's node_modules)
  web/            static Web bundle
  config/         VERSION and notes

Release tree (out/package/Linger-<version>-for-kanlinux, built by package):
  linger          relocatable launcher (system Node, voice-free roles;
                  starts the bundled llama-server when a model resolves)
  linger-browser-launcher.sh
                  desktop/dock entry: start the stack if needed, open the
                  browser at http://localhost:3000
  bin/            stripped teamhub, migrate, account + the bundled llama.cpp
                  tools (llama-server, llama-cli, llama-completion,
                  llama-bench, llama-mtmd-cli, llama-gguf-split with their
                  non-system .so, \$ORIGIN RPATH,
                  staged from the ggml-hexagon x86-64 build — see
                  KAN_GGMLHEXAGON_PATH / KAN_GGMLHEXAGON_BIN / KAN_VULKAN_LIB)
  llm/            model dir: place exactly one .gguf here to run it, or point
                  Settings › Models at one anywhere on this machine
  services/       Node Services bundles + production externals (no voice)
  web/            static Web bundle + bundled static host
  computer-release/   /install payload for Connect-your-computer
  config/         VERSION, notes, optional linger.env
  LICENSE, NOTICE, LICENSE.llama.cpp, linger.png
                  Linger's license/notices, the llama.cpp runtime's license,
                  and the logo

Examples:
  ./scripts/build.sh preflight
  ./scripts/build.sh build
  ./scripts/build.sh package
  ./scripts/build.sh package_run
  ./scripts/build.sh package_stop
  ./scripts/build.sh run
  ./scripts/build.sh stop
  ./scripts/build.sh clean

See CONTRIBUTING.md for day-to-day development with pnpm dev.
EOF
}

# ---------------------------------------------------------------------------
# entry
# ---------------------------------------------------------------------------

if [ $# -eq 0 ]; then
    show_usage
    exit 1
fi

case "$1" in
    help|-h|--help)
        show_usage
        exit 0
        ;;
    preflight)
        preflight
        ;;
    build)
        build
        ;;
    package)
        package_release
        ;;
    package_run)
        package_run
        ;;
    package_stop)
        package_stop
        ;;
    run)
        run_stack
        ;;
    stop)
        stop_stack
        ;;
    clean)
        clean
        ;;
    *)
        show_usage
        exit 1
        ;;
esac
