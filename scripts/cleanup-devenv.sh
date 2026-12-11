#!/usr/bin/env bash
# Remove this machine's Linger state from the home directory, so the next
# deploy.sh run starts from what a fresh OS would. Everything here belongs to
# one user — nothing outside $HOME is touched, and no root is needed.
#
# The user-space PostgreSQL cluster goes too, which drops the databases in it
# (the development one included). Say --yes to run without being asked.
#   ./scripts/cleanup-devenv.sh [--yes]
set -euo pipefail

# One entry per line; globs are fine. This list is the whole cleanup surface.
TARGETS=(
    "${HOME}/.local/state/linger"
    "${HOME}/.local/share/linger"
    "${HOME}/.local/bin/linger"
    "${HOME}/.local/bin/linger-computer"
    "${HOME}/.local/bin/linger-computer-"*
    "${HOME}/.local/share/applications/linger.desktop"
    "${HOME}/.config/Linger"
    "${HOME}/.linger"
    "${HOME}/.local/pgsql"
)

yes=0
if [[ "${1:-}" == "--yes" ]]; then
    yes=1
elif (( $# > 0 )); then
    printf 'usage: cleanup-devenv.sh [--yes]\n' >&2
    exit 2
fi

found=()
for target in "${TARGETS[@]}"; do
    if [ -e "${target}" ] || [ -L "${target}" ]; then
        found+=("${target}")
    fi
done

if (( ${#found[@]} == 0 )); then
    printf '[cleanup] nothing of Linger is in %s\n' "${HOME}"
    exit 0
fi

printf '[cleanup] will remove:\n'
printf '  %s\n' "${found[@]}"
if [ -d "${HOME}/.local/pgsql" ]; then
    printf '[cleanup] the PostgreSQL cluster in ~/.local/pgsql goes with it,\n'
    printf '[cleanup] and every database in it (the development one included).\n'
fi

if (( yes == 0 )); then
    printf 'Proceed? [y/N] '
    read -r answer
    case "${answer}" in
        y | Y | yes | YES) ;;
        *)
            printf '[cleanup] nothing removed\n'
            exit 1
            ;;
    esac
fi

# Stop the cluster before its files go away: a postmaster whose data
# directory is deleted keeps answering on the port and then fails every query.
if [ -d "${HOME}/.local/pgsql/data" ] && command -v pg_ctl >/dev/null 2>&1; then
    printf '[cleanup] stopping PostgreSQL\n'
    pg_ctl -D "${HOME}/.local/pgsql/data" stop -m immediate >/dev/null 2>&1 || true
fi

for target in "${found[@]}"; do
    # A workspace the Computer handed to an Agent seeds read-only Skill files,
    # and rm cannot unlink a file inside a directory that is not writable.
    chmod -R u+w "${target}" 2>/dev/null || true
    rm -rf "${target}"
done
printf '[cleanup] removed %d entries from %s\n' "${#found[@]}" "${HOME}"
