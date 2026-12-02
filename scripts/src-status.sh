#!/usr/bin/env bash
# Read-only status table for submodules under src/ that .gitmodules declares and whose paths
# resolve safely; checked-out submodules are walked recursively. Prints a markdown table to stdout.
#
# Usage: scripts/src-status.sh [WORKSPACE_ROOT]
#   WORKSPACE_ROOT defaults to the git toplevel of the current directory.
#
# Env:
#   SRC_STATUS_NO_GH=1      skip gh entirely; the Open issues column shows n/a.
#   SRC_STATUS_GH_TIMEOUT   seconds before gh is killed (default 30). Requires
#                           timeout(1); without it gh is skipped and shows n/a.
#
# Read-only: no git fetch, no index writes (git runs with --no-optional-locks),
# no network except `gh issue list`. A gh failure shows n/a in the Open issues column.
set -euo pipefail

export GH_PROMPT_DISABLED=1

usage() { echo "usage: $(basename "$0") [WORKSPACE_ROOT]" >&2; }

if [ "$#" -gt 1 ]; then
  usage
  exit 2
fi

if [ "$#" -eq 1 ]; then
  [ -d "$1" ] || { echo "src-status: not a directory: $1" >&2; exit 2; }
  WS="$(cd -- "$1" && pwd -P)"
else
  WS="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "src-status: not inside a git repo; pass WORKSPACE_ROOT" >&2
    exit 2
  }
  WS="$(cd -- "$WS" && pwd -P)"
fi

WSCONF_PROG=src-status
. "$(dirname -- "${BASH_SOURCE[0]}")/lib/workspace-conf.sh"
wsconf_load "$WS"
WORKSPACE_OWNER="${WORKSPACE_OWNER-}"
DEFAULT_BRANCH="${DEFAULT_BRANCH:-main}"

# The realpath of <root>/src/: every emitted row must resolve under it.
SRC_REAL="$WS/src"
if [ -d "$WS/src" ]; then
  SRC_REAL="$(cd -- "$WS/src" && pwd -P)"
fi

# Only a positive plain integer is a valid bound: GNU timeout treats 0, 00,
# 0.0, +0, 0s ... as "disabled", so anything set that fails falls back to 30
# and warns (set-but-empty included); only a truly unset variable is silent.
GH_TIMEOUT=30
if [ -n "${SRC_STATUS_GH_TIMEOUT+x}" ]; then
  if [[ "$SRC_STATUS_GH_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    GH_TIMEOUT="$SRC_STATUS_GH_TIMEOUT"
  else
    printf 'src-status: warning: invalid SRC_STATUS_GH_TIMEOUT %q; using 30\n' "$SRC_STATUS_GH_TIMEOUT" >&2
  fi
fi

# SRC_STATUS_NO_GH: "1" skips gh; unset, empty or "0" runs it; any other value
# warns and fails safe by skipping gh. Unlike GH_TIMEOUT, empty NO_GH is
# deliberately valid (same as "0": runs gh quietly), so set-but-empty is quiet.
GH_OFF=0
case "${SRC_STATUS_NO_GH:-0}" in
  1) GH_OFF=1 ;;
  0) ;;
  *)
    printf 'src-status: warning: invalid SRC_STATUS_NO_GH %q (use 1 or 0); skipping gh\n' "$SRC_STATUS_NO_GH" >&2
    GH_OFF=1
    ;;
esac

# Resolved paths already walked (cycle guard). The root is walked first.
declare -A VISITED=()
BR=""; AB=""; DIRTY=""

# is_safe_raw RAW: validates a .gitmodules path string exactly as written,
# before any normalisation or prefixing. Rejects empty, absolute, leading "./",
# trailing "/", empty components, and "." or ".." components.
is_safe_raw() {
  local raw="$1" c
  local -a parts=()
  # Control characters (newline, CR, tab, ESC, ...) are never legitimate.
  if [[ "$raw" =~ [[:cntrl:]] ]]; then return 1; fi
  case "$raw" in
    ""|/*|./*|*/|*//*) return 1 ;;
  esac
  IFS=/ read -r -a parts <<<"$raw" || true
  for c in "${parts[@]}"; do
    case "$c" in
      ""|.|..) return 1 ;;
    esac
  done
  return 0
}

# in_src REAL_PATH: true if the resolved path lies strictly under the realpath
# of <root>/src/.
in_src() {
  case "$1" in
    "$SRC_REAL"/*) return 0 ;;
  esac
  return 1
}

# parse_remote URL -> sets R_LABEL (owner/repo for GitHub, host:path otherwise,
# raw value for local paths) and R_GITHUB (1 if GitHub, else 0).
parse_remote() {
  local url="$1" host="" path=""
  R_GITHUB=0
  if [[ "$url" =~ [[:cntrl:][:space:]] ]]; then
    R_LABEL="(invalid url)"
    return 0
  fi
  url="${url%/}"
  url="${url%.git}"
  case "$url" in
    "")
      R_LABEL="-"
      return 0
      ;;
    git@*:*)
      host="${url#git@}"
      host="${host%%:*}"
      path="${url#*:}"
      ;;
    ssh://*|https://*|http://*|git://*)
      url="${url#*://}"
      url="${url#*@}"
      host="${url%%/*}"
      host="${host%%:*}"
      path="${url#*/}"
      ;;
    *)
      R_LABEL="$url"
      return 0
      ;;
  esac
  path="${path#/}"
  if [ "$host" = "github.com" ]; then
    R_LABEL="$path"
    # Only owner/repo shapes are ever handed to gh.
    if [[ "$path" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+$ ]]; then R_GITHUB=1; fi
  else
    R_LABEL="$host:$path"
  fi
}

# owner_in_scope: WORKSPACE_OWNER empty means no owner scope (any GitHub remote, as before);
# otherwise the owner of R_LABEL must match it case-insensitively.
owner_in_scope() {
  [ -z "$WORKSPACE_OWNER" ] && return 0
  local o="${R_LABEL%%/*}"
  [ "${o,,}" = "${WORKSPACE_OWNER,,}" ]
}

# open_issues -> echoes an open issue count, or n/a. Uses R_GITHUB and R_LABEL.
# gh runs only under timeout(1) (-k 2 escalates to KILL for TERM-ignoring
# processes); without timeout(1) gh is skipped. --limit 1000 keeps the count
# from being capped at gh's default page size.
open_issues() {
  if [ "$GH_OFF" = "1" ] || [ "$R_GITHUB" != "1" ] || ! owner_in_scope \
     || ! command -v gh >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1; then
    echo "n/a"
    return 0
  fi
  local n=""
  n="$(timeout -k 2 "$GH_TIMEOUT" gh issue list --repo "$R_LABEL" --state open \
        --limit 1000 --json number --jq length </dev/null 2>/dev/null)" || n=""
  case "$n" in
    ""|*[!0-9]*) echo "n/a" ;;
    1000) echo "1000+" ;;
    *) echo "$n" ;;
  esac
}

# repo_status ABS_PATH REAL_PATH -> sets BR, AB, DIRTY for a checked-out
# submodule. A failed toplevel check gives an (error) row. Other git failures show in the branch,
# ahead/behind or dirty columns as (detached), n/a (...) or ?.
# --no-optional-locks stops git status from refreshing and rewriting the index.
repo_status() {
  local p="$1" real="$2" top="" counts="" behind="" ahead="" st=""
  # The repo must be its own toplevel, else git would ascend into a parent.
  top="$(git --no-optional-locks -C "$p" rev-parse --show-toplevel 2>/dev/null)" || top=""
  if [ -z "$top" ] || [ "$(cd -- "$top" 2>/dev/null && pwd -P || true)" != "$real" ]; then
    BR="(error)"; AB="-"; DIRTY="-"
    return 0
  fi
  BR="$(git --no-optional-locks -C "$p" symbolic-ref --short -q HEAD 2>/dev/null || true)"
  if [ -z "$BR" ]; then
    BR="(detached)"
    AB="n/a (detached)"
  elif ! git --no-optional-locks -C "$p" rev-parse -q --verify '@{u}' >/dev/null 2>&1; then
    AB="n/a (no upstream)"
  elif counts="$(git --no-optional-locks -C "$p" rev-list --left-right --count '@{u}...HEAD' 2>/dev/null)" \
       && [ -n "$counts" ]; then
    read -r behind ahead <<<"$counts" || true
    AB="+${ahead:-?}/-${behind:-?}"
  else
    AB="n/a (bad upstream)"
  fi

  if st="$(git --no-optional-locks -C "$p" status --porcelain 2>/dev/null)"; then
    if [ -n "$st" ]; then DIRTY="yes"; else DIRTY="no"; fi
  else
    DIRTY="?"
  fi
}

# md_escape VALUE -> sets ESC. Backslash first, then markdown punctuation.
md_escape() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//|/\\|}"
  v="${v//\*/\\*}"
  v="${v//_/\\_}"
  v="${v//\`/\\\`}"
  v="${v//</\\<}"
  v="${v//>/\\>}"
  v="${v//\[/\\[}"
  v="${v//\]/\\]}"
  ESC="$v"
}

emit_row() {
  local out="" v
  for v in "$@"; do
    md_escape "$v"
    out="$out $ESC |"
  done
  printf '|%s\n' "$out"
}

# walk REPO_ABS PREFIX: emits rows for submodules declared in REPO_ABS's
# .gitmodules whose workspace-relative path is under src/, then recurses into
# checked-out submodules. Recursion stops at any resolved path already
# visited, so symlink cycles terminate without a depth cap. A failing entry is
# reported or skipped, and the walk continues.
walk() {
  local dir="$1" prefix="$2"
  local gm="$dir/.gitmodules"
  local rec key raw name rel abs url real checked issues
  local -A seen=()
  [ -f "$gm" ] || return 0
  # A parse failure is not an empty file: warn, keep going (exit stays 0).
  if ! git config -f "$gm" --list >/dev/null 2>&1; then
    echo "src-status: warning: cannot parse $gm; skipping its submodules" >&2
    return 0
  fi

  while IFS= read -r -d '' rec; do
    # -z record: "<key>\n<value>"; the value itself may contain newlines.
    key="${rec%%$'\n'*}"
    if [ "$key" = "$rec" ]; then raw=""; else raw="${rec#*$'\n'}"; fi
    name="${key#submodule.}"
    name="${name%.path}"

    # Validate the whole raw value first; only then join it onto the prefix.
    if ! is_safe_raw "$raw"; then
      printf 'src-status: skipping unsafe submodule path (raw): %q\n' "$raw" >&2
      continue
    fi
    if [ -n "$prefix" ]; then rel="$prefix/$raw"; else rel="$raw"; fi
    [ -z "${seen[$rel]:-}" ] || continue
    seen["$rel"]=1

    abs="$WS/$rel"
    url=""
    IFS= read -r -d '' url < <(git config -z -f "$gm" --get "submodule.$name.url" 2>/dev/null || true) || true
    parse_remote "$url"

    # Resolve symlinks in every existing component (missing tail kept as-is),
    # so a missing leaf under an escaping symlink is still caught.
    real="$(realpath -m -- "$abs" 2>/dev/null || true)"
    if [ -z "$real" ]; then
      echo "src-status: skipping $rel (cannot resolve)" >&2
      continue
    fi

    checked=0
    if [ -d "$abs" ] && [ -e "$abs/.git" ]; then
      checked=1
    fi

    case "$rel" in
      src/*)
        if ! in_src "$real"; then
          echo "src-status: skipping $rel (resolves outside src/)" >&2
          continue
        fi
        if [ "$checked" -eq 1 ]; then
          repo_status "$abs" "$real"
        else
          BR="(not checked out)"
          AB="-"
          DIRTY="-"
        fi
        issues="$(open_issues)"
        emit_row "$rel" "$R_LABEL" "$BR" "$AB" "$DIRTY" "$issues"
        ;;
    esac

    # Recurse only into repos that stay inside the workspace.
    if [ "$checked" -eq 1 ] && [ "$BR" != "(error)" ] && [ -n "$real" ] \
       && [ -z "${VISITED[$real]:-}" ]; then
      case "$real" in
        "$WS"/*)
          VISITED["$real"]=1
          walk "$abs" "$rel"
          ;;
      esac
    fi
    BR=""
  done < <(git config -z -f "$gm" --get-regexp '^submodule\..*\.path$' 2>/dev/null || true)
}

echo "| Path | Remote | Branch | Ahead/Behind | Dirty | Open issues |"
echo "| --- | --- | --- | --- | --- | --- |"
VISITED["$WS"]=1
walk "$WS" ""
