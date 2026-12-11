#!/usr/bin/env bash
set -euo pipefail

# Formats, lints and checks the English-only rule on the files a change adds
# or modifies. Published built-in Skill versions are immutable and never
# reformatted. Translation catalogs under apps/{web,desktop}/src/i18n/locales/,
# the bilingual release changelog at docs/changelog/releases.json, and the
# root README.md (internal team documentation) are formatted like any other
# file and are the only places the English-only rule does not apply.
#
# Usage: check-changed-files.sh <base> <head>   diff two commits (the gate)
#        check-changed-files.sh <base> --worktree
#          diff the working tree, plus untracked files (local make check)
#        check-changed-files.sh <base> <head> <app-linted-paths>
#          also skip ESLint under the prefixes listed one per line in the
#          file; prettier and the English-only check still cover them

if (($# != 2 && $# != 3)); then
  echo "Usage: $0 <base> (<head> [<app-linted-paths>] | --worktree)" >&2
  exit 2
fi
base=$1
app_linted=()
if (($# == 3)); then
  [[ "$2" != --worktree ]] || {
    echo "Usage: $0 <base> (<head> [<app-linted-paths>] | --worktree)" >&2
    exit 2
  }
  while IFS= read -r prefix; do
    if [[ -n "$prefix" ]]; then app_linted+=("$prefix"); fi
  done <"$3"
fi
if [[ "$2" == --worktree ]]; then
  list_changed() {
    git -c core.quotePath=false diff -z --name-only --no-renames --diff-filter=ACMRT "$base"
    git -c core.quotePath=false ls-files -z --others --exclude-standard
  }
else
  head=$2
  list_changed() {
    git -c core.quotePath=false diff -z --name-only --no-renames --diff-filter=ACMRT "$base" "$head"
  }
fi

prettier_files=()
eslint_files=()
english_only_files=()
while IFS= read -r -d '' file; do
  [[ "$file" =~ ^skills/builtin/[^/]+/[^/]+/ ]] && continue
  [[ -f "$file" ]] || continue
  case "$file" in
    *.cjs | *.css | *.html | *.js | *.json | *.jsonc | *.jsx | *.md | *.mdx | *.mjs | *.mts | *.scss | *.ts | *.tsx | *.yaml | *.yml)
      prettier_files+=("$file")
      ;;
  esac
  case "$file" in
    *.cjs | *.cts | *.js | *.jsx | *.mjs | *.mts | *.ts | *.tsx)
      app_lints=false
      for prefix in ${app_linted[@]+"${app_linted[@]}"}; do
        if [[ "$file" == "$prefix"* ]]; then
          app_lints=true
          break
        fi
      done
      if [[ "$app_lints" == false ]]; then eslint_files+=("$file"); fi
      ;;
  esac
  # Translation catalogs, the bilingual release changelog catalog, and the
  # root README.md (internal team documentation).
  case "$file" in
    README.md | apps/web/src/i18n/locales/* | apps/desktop/src/i18n/locales/* | docs/changelog/releases.json) ;;
    *) english_only_files+=("$file") ;;
  esac
done < <(list_changed)
if ((${#prettier_files[@]} > 0)); then
  pnpm exec prettier --check "${prettier_files[@]}"
fi
if ((${#eslint_files[@]} > 0)); then
  pnpm exec eslint "${eslint_files[@]}"
fi

# The repository is English-only. Only CJK ideographs are rejected, so tests
# may still use kana, Hangul, and full-width punctuation as unspaced scripts.
# The scan runs on Node rather than `git grep -P`, which needs a git built with
# PCRE; it skips binary files as `git grep -I` does. It exits 2 on a match, 0
# when clean, and any other status means the scan could not run and must fail
# the check rather than pass it.
if ((${#english_only_files[@]} > 0)); then
  cjk_status=0
  node -e '
const { readFileSync } = require("node:fs");
const ranges = [[0x3400, 0x4dbf], [0x4e00, 0x9fff], [0xf900, 0xfaff]];
let found = false;
for (const file of process.argv.slice(1)) {
  const bytes = readFileSync(file);
  if (bytes.subarray(0, 8000).includes(0)) continue;
  const lines = bytes.toString("utf8").split("\n");
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    for (let j = 0; j < line.length; ) {
      const point = line.codePointAt(j);
      if (ranges.some(([lo, hi]) => point >= lo && point <= hi)) {
        process.stdout.write(`${file}:${i + 1}:${line}\n`);
        found = true;
        break;
      }
      j += point > 0xffff ? 2 : 1;
    }
  }
}
process.exit(found ? 2 : 0);
' -- "${english_only_files[@]}" || cjk_status=$?
  if ((cjk_status == 2)); then
    echo "Changed files contain Chinese characters; the repository is English-only (see AGENTS.md)." >&2
    exit 1
  elif ((cjk_status != 0)); then
    echo "The English-only check could not run (the CJK scan exited $cjk_status)." >&2
    exit 1
  fi
fi
