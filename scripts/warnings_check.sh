#!/usr/bin/env bash
# Compiler-warnings gate — run by .git/hooks/pre-commit (and usable standalone
# or from CI). Type-checks every shipped entry point with the compiler's
# default warning level: `--no-codegen` runs macro expansion + semantic
# analysis only, so it surfaces the same warnings a full build would but
# skips codegen/linking (~seconds with a warm cache instead of minutes).
#
# Fails (exit 1) on any compile error or on a single "Warning:" line — the
# project's release builds pass --warnings none, so anything the compiler
# reports here would otherwise ship silently.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ENTRY_POINTS=(src/h2code.cr bin/hless.cr src/tg_bot/main.cr)

status=0
for entry in "${ENTRY_POINTS[@]}"; do
  set +e
  out="$(crystal build "$entry" --no-codegen --no-color 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "warnings check: compile error in $entry" >&2
    echo "$out" >&2
    status=1
    continue
  fi
  if grep -q '^Warning:' <<<"$out"; then
    echo "warnings check: $entry emits compiler warnings:" >&2
    echo "$out" >&2
    status=1
  fi
done

if [ "$status" -eq 0 ]; then
  echo "warnings check: no compiler warnings in ${ENTRY_POINTS[*]}"
fi
exit "$status"