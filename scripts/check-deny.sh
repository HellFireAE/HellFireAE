#!/usr/bin/env bash
# Fail when a tracked text file contains a DENY_STRINGS term from workspace.conf
# (comma-separated, case-insensitive, fixed strings). Each term is trimmed of
# surrounding whitespace; empty terms are skipped. Empty DENY_STRINGS passes.
# Uses git grep -I, so binary files are skipped. Only tracked files are searched;
# untracked and ignored files are not read.
# workspace.conf and workspace.conf.example are skipped: they hold the terms themselves.
set -uo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "check-deny: not inside a git repo" >&2; exit 2; }
WSCONF_PROG=check-deny
. "$(dirname -- "${BASH_SOURCE[0]}")/lib/workspace-conf.sh"
wsconf_load "$ROOT"
DENY_STRINGS="${DENY_STRINGS-}"

if [ -z "$DENY_STRINGS" ]; then
  echo "check-deny: DENY_STRINGS is empty; nothing to check"
  exit 0
fi

hits=0
IFS=',' read -ra terms <<< "$DENY_STRINGS"
for t in "${terms[@]}"; do
  t="${t#"${t%%[![:space:]]*}"}"
  t="${t%"${t##*[![:space:]]}"}"
  [ -n "$t" ] || continue
  out="$(git -C "$ROOT" grep -I -n -i -F -e "$t" -- . ':!workspace.conf' ':!workspace.conf.example' 2>/dev/null)" && rc=0 || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "$out" | sed 's/^/check-deny: denied term in tracked file: /'
    hits=$((hits + 1))
  elif [ "$rc" -gt 1 ]; then
    echo "check-deny: git grep failed for a term" >&2
    exit 2
  fi
done

if [ "$hits" -gt 0 ]; then
  echo "check-deny: FAILED ($hits denied term(s) found)" >&2
  exit 1
fi
echo "check-deny: ok"
