#!/usr/bin/env bash
# compas.sh: per-track router state (successor to router.sh; spec conductor/tracks/compas-per-track-state_20261130).
# Hook entry points (stdin: exactly one JSON object): session-start, pretool (main-thread and child gates, Bash guards),
# subagent-stop (per-track stop correlation, Teacher verdicts). CLI: init, phase, reset [--track <label>], learning <label>,
# plus the transcript-label and handback-verdict readers.
# Session id: --session; else, from stdin, the payload session_id; else env CLAUDE_SESSION_ID. Present stdin that is not
# exactly one JSON object is refused (exit 2) and never falls back to the env. Empty or whitespace-only stdin falls back to env.
# State: $COMPAS_STATE_DIR/<sid>.json (default $HOME/.claude/state/compas) with one entry per plan.md phase label under `tracks`.
# Quarantine markers: $COMPAS_STATE_DIR/quarantine/<label>.json. The legacy router.sh state is only read (spec Requirement 2).
# A label that fails the validator is rejected, never transformed; a legacy label that fails it is mapped to
# legacy:<first 12 hex of sha256> (spec Definitions, Requirement 2). Legacy repo_tier: a present string is copied verbatim,
# an absent one defaults to "unknown"; a present non-string makes the legacy state non-importable (one note, nothing written).
# Child (subagent) calls take their grade from their own track entry, found through the transcript label (spec Requirement 4).
# Residuals R1 and R2 (spec Requirement 6) are documented in the spec, not closed here.
LABEL_RE='^[A-Za-z0-9._:-]{1,64}$'
QUARANTINE_STRIKES=3
TEACHER_TYPE="action"
# Plan is retired (conductor-engine ADR 0025, cited as proposed): every main-thread and child Agent(Plan) is denied with this text.
RETIRED_MSG='Agent(Plan) is retired (conductor-engine ADR 0025). Recon is Agent(Explore, haiku) or Agent(feelings) with TRACK and READ-ONLY; the Teacher (action) writes the plan in phase plan.'
USAGE='usage: compas.sh init [--session <sid>] | phase [--session <sid>] <label> | reset [--session <sid>] [--track <label>] | learning [--session <sid>] <label> | pretool | subagent-stop | session-start | transcript-label <path>|--payload | handback-verdict <path>'
deny() { echo "compas: ${1:-denied}" >&2; exit 2; }
note() { echo "compas: $1" >&2; }
command -v jq >/dev/null || deny 'jq missing'
# JQDEFS: the jq definitions shared with agent-gate-compas.sh (compas-validate.jq beside this script; re-gate 11). Anchors are
# \A and \z because jq's ^ and $ can match around newlines. A missing or unreadable file denies: no validator, no state.
JQDEFS=$(cat -- "$(dirname -- "$0")/compas-validate.jq" 2>/dev/null) && [[ -n $JQDEFS ]] || deny 'validator file compas-validate.jq missing'
valid_label() { [[ $1 =~ $LABEL_RE && $1 != . && $1 != .. ]]; }
# Command-position prefix (router.sh CMDPOS): start of line or after ; & | ( or backtick, then optional wrappers and path.
# The path part also takes backslash escapes (\\. is one escaped character), so a shell-quoted directory such as sp\ ace/
# still counts as the command path; the path part stops at unescaped space, ; & and |.
NL=$'\n'
CMDPOS='(^|[;&|(`'"$NL"'][[:space:]]*)([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*((env|exec|npx|bunx|sudo|ddev|bash|sh)[[:space:]]+)*(([^[:space:];&|\\]|\\.)*/)?'
# Main-thread test runs (best-effort, router.sh TEST_RE).
CMDPOS_T='(^|[;&|(`][[:space:]]*)([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*((env|exec|npx|bunx|sudo|ddev|bash|sh)[[:space:]]+)*([^[:space:];&|]*/)?'
TEST_RE="${CMDPOS_T}((bash|sh|zsh)[[:space:]]+[^[:space:];&|]*\\.test\\.sh|(npm|pnpm|yarn|bun)[[:space:]]+(run[[:space:]]+)?test[^[:space:];&|)\`]*|(pytest|phpunit|jest|vitest|mocha|bats)([[:space:];&|)\`]|\$)|(make|gmake)[[:space:]]+test([[:space:];&|)\`]|\$)|(go|cargo)[[:space:]]+test([[:space:];&|)\`]|\$)|(python3?|php)[[:space:]]+-m[[:space:]]+(pytest|unittest)([[:space:];&|)\`]|\$)|composer[[:space:]]+(run[[:space:]]+)?test([[:space:];&|)\`]|\$))"
# Compas reset is human-only: no Bash call from the main thread or a child may run it.
RESET_RE="${CMDPOS}(router|compas)\\.sh[[:space:]]+reset([[:space:];&|)\`]|\$)"
# Plan phase changes are Maintainer-only (main thread); children may not run them.
PHASE_RE="${CMDPOS}(router|compas)\\.sh[[:space:]]+phase([[:space:];&|)\`]|\$)"
# Heredoc opener (quoted or not; <<- too). Group 1 is the character before <<, so <<< is no opener. Group 3 is the quote, 4 the delimiter.
HDO_RE='(^|[^<])<<(-?)[[:space:]]*(\\|'"'"'|")?([A-Za-z_][A-Za-z0-9_]*)'
# Learning records are a Maintainer action; children may not run them.
LEARN_RE="${CMDPOS}compas\\.sh[[:space:]]+learning([[:space:];&|)\`]|\$)"
# Child git push (router.sh push_re).
PUSH_RE='(^|[[:space:];&|(`"'\''/])git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+(push|send-pack)([[:space:];&|)`"'\'']|$)'
# Child remote mutation (best-effort; matched on the lowercased command, router.sh REMOTE_RES).
GP='(^|[[:space:];&|(`"'"'"'/])git([[:space:]]+(-c[[:space:]]+[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+'
GE='([[:space:];&|)`"'"'"']|$)'
GH='(^|[[:space:];&|(`"'"'"'/])gh[[:space:]]+([^;&|]*[[:space:]])?'
REMOTE_RES=(
  "${GP}remote[[:space:]]+(add|set-url|remove|rm|rename)${GE}"
  "${GP}branch[[:space:]]+([^;&|]*[[:space:]])?(-d|--delete)[[:space:]]+([^;&|]*[[:space:]])?(-r|--remotes)${GE}"
  "${GP}branch[[:space:]]+([^;&|]*[[:space:]])?(-r|--remotes)[[:space:]]+([^;&|]*[[:space:]])?(-d|--delete)${GE}"
  "${GP}branch[[:space:]]+([^;&|]*[[:space:]])?-(dr|rd)${GE}"
  "${GP}update-ref[[:space:]]+([^;&|]*[[:space:]])?(-d|--delete)[[:space:]]+([^;&|]*[[:space:]])?refs/remotes"
  "${GP}update-ref[[:space:]]+([^;&|]*[[:space:]])?refs/remotes[^;&|]*[[:space:]](-d|--delete)${GE}"
  "${GH}pr[[:space:]]+(merge|close|create|review)${GE}"
  "${GH}release[[:space:]]+create${GE}"
  "${GH}api[[:space:]]+([^;&|]*[[:space:]])?(-x[[:space:]]*|--method[[:space:]=]+)(post|put|patch|delete)${GE}"
)
# Implicit POST: gh api plus a body flag in the same command segment, without explicit -X/--method GET.
GH_API_RE="${GH}api([[:space:]]|\$)"
GH_BODY_RE='[[:space:]](-f[^[:space:]]*|--field|--raw-field|--input)([[:space:]=]|$)'
GH_GET_RE='[[:space:]](-x[[:space:]]*|--method[[:space:]=]+)get([[:space:]"'"'"')`]|$)'
state_dir=${COMPAS_STATE_DIR:-$HOME/.claude/state/compas}
router_dir=${ROUTER_STATE_DIR:-$HOME/.claude/state/router}
# Hardened transcript open (spec Definitions, Hardened transcript reader). Validates $1 and opens it ONCE on a
# descriptor stored in $ctfd; the caller reads from "$ctfd" and closes it with: exec {ctfd}<&-.
# Returns 1 with nothing left open when the path is rejected.
compas_open_transcript() {
  local tp=$1 root=${ROUTER_TRANSCRIPT_ROOT:-${HOME:-}/.claude/projects} rr rp fp nl=$'\n' cr=$'\r'
  ctfd=
  [[ -n $tp && -n $root && $tp == /* && $root == /* ]] || return 1
  [[ $tp != *"$nl"* && $tp != *"$cr"* && $root != *"$nl"* && $root != *"$cr"* ]] || return 1
  [[ /$tp/ != */../* && /$tp/ != */./* ]] || return 1
  [[ -f $tp && -r $tp ]] || return 1
  rr=$(realpath -e -- "$root" 2>/dev/null && printf x) || return 1
  rr=${rr%"$nl"x}; [[ $rr == /* && $rr != *"$nl"* ]] || return 1
  rp=$(realpath -e -- "$tp" 2>/dev/null && printf x) || return 1
  rp=${rp%"$nl"x}; [[ $rp == "${rr%/}"/* && $rp != *"$nl"* && -f $rp ]] || return 1
  { exec {ctfd}<"$tp"; } 2>/dev/null || { ctfd=; return 1; }
  fp=$(readlink -f -- "/proc/self/fd/$ctfd" 2>/dev/null && printf x) || fp=
  fp=${fp%"$nl"x}
  if [[ $fp != "${rr%/}"/* || $fp == *"$nl"* || ! -f /dev/fd/$ctfd ]]; then exec {ctfd}<&-; ctfd=; return 1; fi
  return 0
}
# Transcript label (spec Definitions, Transcript label): prints the validated TRACK label of the first user record
# within the first 1 MiB, or prints nothing (unresolved). Never fails and never prints transcript text.
compas_transcript_label() {
  local lab
  compas_open_transcript "$1" || return 0
  lab=$(head -c 1048576 <&"$ctfd" 2>/dev/null | jq -R -n -r '
    def txt: (.message.content? // null) as $c
      | if ($c | type) == "string" then $c
        elif ($c | type) == "array" then [$c[] | select(type == "object" and .type == "text") | (.text | if type == "string" then . else "" end)] | join("")
        else "" end;
    first(inputs | (try fromjson catch empty) | select(type == "object")
      | select((.type // "") == "user" or ((.message.role? // "") == "user"))) | txt
    | split("\n") | map(select(test("^\\s*$") | not)) | (.[0] // "")
    | sub("\r$"; "")
    | select(test("\\ATRACK: [A-Za-z0-9._:-]{1,64}\\z")) | .[7:]
    | select(. != "." and . != "..")
  ' 2>/dev/null)
  exec {ctfd}<&-
  [[ -n $lab ]] && printf '%s\n' "$lab"
  return 0
}
# Teacher verdict from a SubagentHandback (spec Definitions, Hardened transcript reader): same behaviour as router.sh
# handback_verdict (last 1 MiB, last SubagentHandback tool_use, last non-blank line exactly VERDICT: PASS|FAIL), but the
# open-and-validate sequence is the shared helper above, not a second copy. Prints PASS, FAIL or nothing. Never fails.
compas_handback_verdict() {
  compas_open_transcript "$1" || return 0
  tail -c 1048576 <&"$ctfd" 2>/dev/null | jq -R -n -r '
    [inputs | (try fromjson catch empty)
      | select(type == "object")
      | select((.type // "") == "assistant" or ((.message.role? // "") == "assistant"))
      | (.message.content? // empty) | select(type == "array") | .[]
      | select(type == "object" and .type == "tool_use" and .name == "SubagentHandback")]
    | last // empty
    | (.input.message? // empty) | select(type == "string")
    | split("\n") | map(select(test("^\\s*$") | not)) | last // empty | sub("\r$"; "")
    | if . == "VERDICT: PASS" then "PASS" elif . == "VERDICT: FAIL" then "FAIL" else empty end
  ' 2>/dev/null
  exec {ctfd}<&-
  return 0
}
# Shell lock and state helpers are defined below; the dispatch at the end of the file runs after every definition.

# ---- denial builders (defined before any payload is read: a refusal can come before the session is resolved) ----------
# known_labels_for SID: space-separated track labels of SID's compas state, or none when the id is invalid, the file is
# absent or the state is not valid. Writes nothing. The session's own labels are known_labels (sid set).
known_labels_for() {
  local k=none
  if [[ $1 =~ ^[A-Za-z0-9_-]{1,128}$ && -f $state_dir/$1.json ]]; then
    k=$(jq -r -s "$JQDEFS if length == 1 and (.[0] | state_ok) then (.[0].tracks | keys_unsorted | if length == 0 then \"none\" else join(\" \") end) else \"none\" end" "$state_dir/$1.json" 2>/dev/null) || k=none
  fi
  printf '%s' "$k"
}
known_labels() { known_labels_for "${sid:-}"; }
# track_deny_for SID LABEL REASON: the ONE builder of every TRACK denial (spec Requirements 3 and 4). LABEL is the resolved
# track label, or empty when none resolved (printed as (unresolved)). Every denial names TRACK: <label>, the reason, and the
# known labels of SID (none when the state is absent or invalid). No dispatch path builds its own message.
track_deny_for() { deny "TRACK: ${2:-(unresolved)}; $3; known labels: $(known_labels_for "$1")"; }
track_deny() { track_deny_for "${sid:-}" "$1" "$2"; }
# dispatch_refuse LABEL REASON NEXT: a main-thread dispatch refusal on one line; NEXT (the unblocking step) is its final clause.
dispatch_refuse() { deny "TRACK: ${1:-(unresolved)}; $2; known labels: $(known_labels); next: $3"; }
# payload_deny TEXT REASON: a refusal of the hook payload before its session is resolved (raw NUL, escaped NUL, missing
# session id). For a pretool Agent or Task call it names TRACK: (unresolved), the reason and the known labels of the session
# id that TEXT carries (none unless that id is a plain string without NUL and its state is valid). Any other call gets the
# plain refusal. TEXT is the payload, or the payload's bytes with the NULs removed.
# agent_deny TEXT: a refusal on the Agent/Task dispatch path (agent_ctx is set by do_pretool, with pre_lab the label resolved
# before the session lock). It names TRACK: <pre_lab> and the known labels through track_deny (Teacher gate 14). Any other
# path keeps the plain deny.
agent_deny() { if [[ -n ${agent_ctx:-} ]]; then track_deny "${pre_lab:-}" "$1"; fi; deny "$1"; }
payload_deny() {
  local psid tn
  if [[ $sub == pretool ]]; then
    tn=$(jq -j 'if (.tool_name | type) == "string" and (.tool_name | contains("\u0000") | not) then .tool_name + "x" else "" end' <<<"$1" 2>/dev/null)
    tn=${tn%x}
    if [[ $tn == Agent || $tn == Task ]]; then
      psid=$(jq -j 'if (.session_id | type) == "string" and (.session_id | contains("\u0000") | not) then .session_id + "x" else "" end' <<<"$1" 2>/dev/null)
      psid=${psid%x}
      track_deny_for "$psid" '' "$2"
    fi
  fi
  deny "$2"
}

# ---- argument and session resolution -------------------------------------------------------------------------------
sub=${1:-}
case $sub in
  init|phase|reset|learning|pretool|subagent-stop|session-start|transcript-label|handback-verdict) ;;
  *) deny "$USAGE" ;;
esac
shift
if [[ $sub == transcript-label && ${1:-} == --payload && $# -eq 1 ]]; then
  # A JSON payload can carry a NUL (as a \u0000 escape) that bash cannot hold: such a path is rejected here, never stripped.
  tp=$(jq -j 'if type == "object" and (.transcript_path | type) == "string" and (.transcript_path | contains("\u0000") | not)
    then .transcript_path + "x" else empty end' 2>/dev/null)
  tp=${tp%x}
  compas_transcript_label "$tp"
  exit 0
fi
if [[ $sub == transcript-label || $sub == handback-verdict ]]; then
  [[ $# -eq 1 ]] || deny "usage: compas.sh $sub <path>"
  if [[ $sub == transcript-label ]]; then compas_transcript_label "$1"; else compas_handback_verdict "$1"; fi
  exit 0
fi
# jget VAR FILTER: sets VAR to the string FILTER yields from the payload, every character kept (re-gate 7). A sentinel is
# appended so the jq output does not end in a newline that command substitution would strip, and it is removed here, so a
# trailing newline, CR, tab or space reaches the validation that follows. A caller's $(...) must not be used: it strips.
jget() { local v; v=$(jq -j "($2) + \"x\"" <<<"$payload" 2>/dev/null) || return 1; printf -v "$1" '%s' "${v%x}"; }
cli_sid=; have_sid=; label=; track=; havetrack=; extra=; cwd=; payload=
while (($#)); do
  case $1 in
    --session) [[ $# -ge 2 ]] || deny '--session needs a value'; cli_sid=$2; have_sid=1; shift 2 ;;
    --session=*) cli_sid=${1#--session=}; have_sid=1; shift ;;
    --track)
      if [[ $sub == reset && $# -ge 2 ]]; then track=$2; havetrack=1; shift 2; else extra=1; shift; fi ;;
    --track=*)
      if [[ $sub == reset ]]; then track=${1#--track=}; havetrack=1; else extra=1; fi; shift ;;
    *)
      if [[ ($sub == phase || $sub == learning) && -z $label ]]; then label=$1; else extra=1; fi; shift ;;
  esac
done
[[ -z $extra ]] || deny "$USAGE"
case $sub in
  phase|learning) [[ -n $label ]] || deny "$USAGE" ;;
esac
if [[ $sub == phase ]]; then
  valid_label "$label" || deny 'phase label must match [A-Za-z0-9._:-]{1,64} and must not be . or ..'
fi
if [[ -n $havetrack ]]; then
  valid_label "$track" || deny 'reset --track label must match [A-Za-z0-9._:-]{1,64} and must not be . or ..'
fi
hook=
case $sub in pretool|subagent-stop|session-start) hook=1 ;; esac
# Hook calls take the session id from stdin only: --session is refused for them (no flag fallback).
if [[ -n $hook && -n $have_sid ]]; then deny "bad payload: '$sub' takes the session id from stdin only; --session is not accepted"; fi
# Stdin is read for hook calls always, and for CLI calls only when no --session was given. The raw bytes go to a file first:
# command substitution silently drops NUL bytes, so they are counted here and refused before any JSON validation.
nuls=0
if [[ -n $hook || -z $have_sid ]] && [[ ! -t 0 ]]; then
  rawin=$(mktemp "${TMPDIR:-/tmp}/compas-stdin.XXXXXX" 2>/dev/null) || deny 'temporary file'
  cat >"$rawin" 2>/dev/null || { rm -f -- "$rawin"; deny 'cannot read payload'; }
  nuls=$(tr -dc '\000' <"$rawin" | wc -c); nuls=${nuls//[[:space:]]/}
  # Refused before the bytes reach a variable: bash warns and drops a NUL inside command substitution (a second stderr line).
  if [[ $nuls != 0 ]]; then stripped=$(tr '\000' ' ' <"$rawin"); rm -f -- "$rawin"; payload_deny "$stripped" 'bad payload: stdin contains a NUL byte; stdin must be exactly one JSON object'; fi
  payload=$(cat "$rawin"); rm -f -- "$rawin"
fi
if [[ -n $hook && -z ${payload//[[:space:]]/} ]]; then
  deny "bad payload: no session id for '$sub' (stdin empty; hook calls take the session id from stdin only)"
fi
if [[ -n ${payload//[[:space:]]/} ]]; then
  # Strict: exactly one JSON object. Trailing data, concatenated objects, non-JSON and non-object input are refused.
  jq -e -s 'length == 1 and (.[0] | type == "object")' <<<"$payload" >/dev/null 2>&1 || deny 'bad payload: no session id; stdin must be exactly one JSON object'
  # A decoded NUL (JSON \u0000) in any string or object key is refused before any field is extracted: bash cannot hold it,
  # so extracting it would silently change the value (e.g. "s\u00001" would become "s1"). The two subagent-stop text fields
  # are exempt: a NUL there is already fail-closed (no verdict, no change; committed NUL cases in compas.test.sh).
  jq -e 'del(.agent_transcript_path, .last_assistant_message) | [.. | (strings, (objects | keys[]))] | any(contains("\u0000")) | not' \
    <<<"$payload" >/dev/null 2>&1 \
    || payload_deny "$payload" 'bad payload: a string in stdin contains a NUL character (escaped NUL); stdin must be exactly one JSON object without NUL'
  # cwd: kept verbatim when nonempty (spec Requirement 8; re-gate 8). A newline, CR or tab is part of the directory name, so it
  # is never a reason to fall back to $PWD; only an absent or empty cwd does. A decoded NUL was refused above.
  jget cwd 'if (.cwd | type) == "string" and (.cwd | length) > 0 and (.cwd | contains("\u0000") | not) then .cwd else empty end'
  if [[ -z $have_sid ]]; then
    jq -e -s '.[0].session_id | type == "string"' <<<"$payload" >/dev/null 2>&1 || payload_deny "$payload" 'bad payload: no session id; session_id must be a string'
    jget cli_sid '.session_id' || payload_deny "$payload" 'bad payload: session_id'
    have_sid=1
  fi
elif [[ -z $have_sid && -z $hook ]]; then
  # Empty or whitespace-only stdin: the env fallback applies to CLI calls only (hook calls take the id from stdin).
  if [[ -n ${CLAUDE_SESSION_ID:-} ]]; then cli_sid=$CLAUDE_SESSION_ID; have_sid=1; fi
fi
if [[ -z $have_sid || -z $cli_sid ]]; then
  [[ -z $hook ]] || payload_deny "$payload" "bad payload: no session id for '$sub' (stdin empty and no CLAUDE_SESSION_ID)"
  deny "no session id for '$sub': pass --session <sid>, set CLAUDE_SESSION_ID, or pipe a JSON payload with session_id on stdin"
fi
sid=$cli_sid
# pretool checks the id in do_pretool, after the tool name is known: a child Agent or Task call must name TRACK: and the labels.
[[ $sub == pretool || $sid =~ ^[A-Za-z0-9_-]{1,128}$ ]] || deny 'invalid session id'

# ---- session lock, state and markers -------------------------------------------------------------------------------
# open_session: takes the session lock (fd 9) and derives the canonical git root (quarantine marker repo_root). Idempotent.
open_session() {
  [[ -n ${opened:-} ]] && return 0
  opened=1
  cwd=${cwd:-$PWD}
  state=$state_dir/$sid.json
  legacy=$router_dir/$sid.json
  mkdir -p "$state_dir" 2>/dev/null || agent_deny 'state directory'
  { exec 9>"$state_dir/$sid.lock"; } 2>/dev/null || agent_deny 'lock'
  flock -x 9 2>/dev/null || agent_deny 'lock'
  # Canonical cwd Git root (same derivation as router.sh qkey): the git toplevel of the payload cwd (else $PWD), else the
  # cwd itself, resolved with cd -P && pwd -P. Sentinel-safe (re-gate 8): $(...) would strip a newline in the directory
  # name, so each result is read with a trailing x and only the command's own newline terminator is removed.
  if qroot=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null && printf x); then qroot=${qroot%x}; qroot=${qroot%$'\n'}; else qroot=$cwd; fi
  if qroot2=$(cd -P -- "$qroot" 2>/dev/null && pwd -P && printf x); then qroot=${qroot2%x}; qroot=${qroot%$'\n'}; else qroot=$cwd; fi
}
# Replaces the compas state with temp file $1. Caller holds the session lock.
save_state() { mv -f -- "$1" "$state" 2>/dev/null || { rm -f -- "$1"; agent_deny 'state write'; }; }
# dir_lock: the shared guard of every label operation (phase, dispatch, reset, learning, migration). It is an exclusive
# flock on the state directory itself, so it creates no file and needs no quarantine/ directory. Lock order: session lock,
# then this guard, then label locks (taken in sorted label order where several). Idempotent. Returns 1 on failure.
dir_lock() {
  [[ ${dlk:-} == 1 ]] && return 0
  { exec {dfd}<"$state_dir"; } 2>/dev/null || return 1
  flock -x "$dfd" 2>/dev/null || return 1
  dlk=1
}
# Takes the label lock (fd 8) for key $1 (valid label or legacy:<hex12>). The caller already holds the session lock
# (fd 9): lock order is session lock, then ONE label lock, held until exit so the marker check, the marker write and
# the state save stay under it (spec Requirement 5, Locking). Idempotent for the same key. Returns 1 on failure.
# Every label this process already holds is listed in $held (space separated). A label is never locked twice: a second
# acquisition on a new descriptor would wait on the first one forever (migration, then reset, in the same process).
label_held() { case " ${held:-} " in *" $1 "*) return 0 ;; esac; return 1; }
label_lock() {
  label_held "$1" && return 0
  dir_lock || return 1
  # fd 8 keeps the first label held; any further label gets its own descriptor, so no held lock is ever released.
  if [[ -n ${llk:-} ]]; then hold_lock "$1"; return; fi
  mkdir -p "$state_dir/quarantine" 2>/dev/null || return 1
  { exec 8>"$state_dir/quarantine/$1.lock"; } 2>/dev/null || return 1
  flock -x 8 2>/dev/null || return 1
  llk=$1; held="${held:-} $1"
}
# hold_lock KEY: takes the flock on quarantine/KEY.lock on a NEW descriptor that stays open until exit, so several label
# locks are held at once (reset of every label). Idempotent for a label already held. Returns 1 on failure.
hold_lock() {
  local hfd
  label_held "$1" && return 0
  dir_lock || return 1
  mkdir -p "$state_dir/quarantine" 2>/dev/null || return 1
  { exec {hfd}>"$state_dir/quarantine/$1.lock"; } 2>/dev/null || return 1
  flock -x "$hfd" 2>/dev/null || return 1
  held="${held:-} $1"
}
# Writes the per-label quarantine marker for key $1 unless it already exists. Takes the label lock for $1.
write_marker() {
  local mk=$state_dir/quarantine/$1.json qt
  label_lock "$1" || return 1
  [[ -e $mk ]] && return 0
  qt=$(mktemp "$state_dir/quarantine/.tmp.XXXXXX" 2>/dev/null) || return 1
  jq -n --arg l "$1" --arg s "$sid" --arg r "$qroot" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{label: $l, session_id: $s, repo_root: $r, timestamp: $t}' 2>/dev/null >"$qt" && mv -f -- "$qt" "$mk" 2>/dev/null || { rm -f -- "$qt"; return 1; }
}
# Ensures the compas state exists (caller holds the session lock). An existing state is validated and kept. Otherwise a
# legacy router.sh state is imported (spec Requirement 2) or a fresh state is created. Returns 1 when a legacy state
# exists but is not importable (one note printed, nothing written). Denies (exit 2) on any write failure.
ensure_state() {
  local tmp kind key h mk ph
  if [[ -e $state ]]; then
    jq -e -s "$JQDEFS length == 1 and (.[0] | state_ok)" "$state" >/dev/null 2>&1 || deny "bad compas state for session $sid"
    return 0
  fi
  tmp=$(mktemp "$state_dir/.compas.XXXXXX") || deny 'temporary file'
  if [[ ! -e $legacy ]]; then
    jq -n --arg sid "$sid" '{session_id: $sid, repo_tier: "unknown", tracks: {}}' >"$tmp" || { rm -f -- "$tmp"; deny 'fresh state'; }
    save_state "$tmp"
    return 0
  fi
  if ! jq -e -s "$JQDEFS length == 1 and (.[0] | legacy_ok)" "$legacy" >/dev/null 2>&1; then
    rm -f -- "$tmp"
    note "legacy router state $legacy is not importable; no compas state written for session $sid"
    return 1
  fi
  # Entry key (spec Requirement 2): a regex-valid label (not . or ..) is kept; absent, empty or non-string is legacy:default;
  # anything else is legacy:<first 12 hex of sha256 over the exact string bytes>, with legacy_label kept as data.
  kind=$(jq -r 'if (.plan_phase | type) != "string" or .plan_phase == "" then "default"
    elif (.plan_phase | test("\\A[A-Za-z0-9._:-]{1,64}\\z")) and .plan_phase != "." and .plan_phase != ".." then "valid"
    else "hex" end' "$legacy") || { rm -f -- "$tmp"; deny 'legacy read'; }
  case $kind in
    default) key='legacy:default' ;;
    valid) key=$(jq -r '.plan_phase' "$legacy") ;;
    *) h=$(jq -j '.plan_phase' "$legacy" | sha256sum) || { rm -f -- "$tmp"; deny 'legacy label hash'; }; key="legacy:${h:0:12}" ;;
  esac
  label_lock "$key" || { rm -f -- "$tmp"; deny "label lock for $key not taken; legacy state left unchanged"; }
  mk=$state_dir/quarantine/$key.json
  ph=$(jq -r '.phase' "$legacy") || { rm -f -- "$tmp"; deny 'legacy read'; }
  if [[ -e $mk ]]; then
    ph=quarantine # an existing marker is preserved unchanged and makes the imported entry quarantined
  elif [[ $ph == quarantine ]]; then
    write_marker "$key" || { rm -f -- "$tmp"; deny "quarantine marker for $key not written; legacy state left unchanged"; }
  fi
  jq -n --slurpfile L "$legacy" --arg sid "$sid" --arg key "$key" --arg kind "$kind" --arg ph "$ph" '
    $L[0] as $o
    | {session_id: $sid,
       repo_tier: (if ($o | has("repo_tier")) then $o.repo_tier else "unknown" end),
       tracks: {($key): ({phase: $ph, explored: ($o.explored // false), planned: ($o.planned // false),
                          executed: ($o.executed // false), strikes: $o.strikes,
                          recon_pending: ($o.recon_pending // false), plan_pending: ($o.plan_pending // false),
                          last_fail: null}
                         + (if $kind == "hex" then {legacy_label: $o.plan_phase} else {} end))}}' >"$tmp" \
    || { rm -f -- "$tmp"; deny 'migration write'; }
  save_state "$tmp"
  return 0
}
# need_state [LABEL]: the session state must exist and validate (caller holds the session lock). A denial names TRACK: LABEL
# (or (unresolved) when no label was resolved) and the known labels, through track_deny (spec Requirements 3 and 4).
need_state() {
  [[ -e $state ]] || track_deny "${1:-}" "no compas state for session $sid"
  jq -e -s "$JQDEFS length == 1 and (.[0] | state_ok)" "$state" >/dev/null 2>&1 || track_deny "${1:-}" "bad compas state for session $sid"
}
# apply [jq args...] FILTER: replaces the session state with the FILTER result applied to [state] (caller holds the lock).
apply() {
  local tmp
  tmp=$(mktemp "$state_dir/.compas.XXXXXX" 2>/dev/null) || agent_deny 'temporary file'
  jq -er -s "$@" "$state" >"$tmp" 2>/dev/null || { rm -f -- "$tmp"; agent_deny 'state transition'; }
  save_state "$tmp"
}
# stop_note LABEL: the ONE builder of the subagent-stop note for a stop that cannot resolve an entry (spec Requirement 6,
# exact text). Exits 0 with no state change. An empty LABEL prints (unresolved).
stop_note() { note "subagent stop with no resolvable TRACK: ${1:-(unresolved)}; state unchanged"; exit 0; }
# payload_str KEY: prints the string field KEY of the hook payload, or nothing. A value with a newline, CR or NUL is
# reported as nothing (the transcript reader would reject it anyway).
payload_str() {
  jq -r --arg k "$1" 'if (.[$k] | type) == "string" and (.[$k] | (contains("\n") or contains("\r") or contains("\u0000")) | not) then .[$k] else "" end' <<<"$payload" 2>/dev/null
}
# prompt_marker: prints the label when the prompt's first non-blank line is exactly `TRACK: <label>` (one trailing CR
# stripped); prints `!invalid` when that line starts with TRACK: but is not an exact valid marker; prints nothing otherwise.
# `!invalid` is not a label (the label alphabet has no `!`), so no track label can collide with the denial sentinel.
prompt_marker() {
  local first lab re='^TRACK: ([A-Za-z0-9._:-]{1,64})$'
  first=$(jq -r '(.tool_input.prompt | if type == "string" then split("\n") | map(select(test("^\\s*$") | not)) | (.[0] // "") | sub("\r$"; "") else "" end)' <<<"$payload" 2>/dev/null)
  if [[ $first =~ $re ]]; then
    lab=${BASH_REMATCH[1]}
    valid_label "$lab" && { printf '%s' "$lab"; return 0; }
    printf '!invalid'
  elif [[ $first == TRACK:* ]]; then
    printf '!invalid'
  fi
}
# Splits a command into segments on ; & | and newline, ignoring separators inside quotes (router.sh split_segments).
split_segments() {
  local s=$1 out= q= c i n=${#1}
  for ((i = 0; i < n; i++)); do
    c=${s:i:1}
    if [[ $q == "'" ]]; then
      [[ $c == "'" ]] && q=
    elif [[ $c == '\' ]]; then
      out+=$c; i=$((i + 1)); c=${s:i:1}
    elif [[ $q == '"' ]]; then
      [[ $c == '"' ]] && q=
    else
      case $c in
        "'"|'"') q=$c ;;
        ';'|'&'|'|'|$'\n') c=$'\n' ;;
      esac
    fi
    out+=$c
  done
  printf '%s\n' "$out"
}
# Blanks quoted text so quoted prose is not read as a command (main-thread TEST_RE only; best-effort). Single quotes and
# $'...' become ''; double-quoted spans become "". Fails toward deny (returns the raw input) when a quote is unterminated,
# a double-quoted span holds $( or a backtick (runs code), or the input exceeds 4096 bytes. A backslash outside quotes
# keeps the next character, so \$ or \' never opens a quote. One pass over quote spans, no per-character loop.
strip_q() {
  local s=$1 out= pre c rest ansi
  local sq_re="^(([^'\\\\]|\\\\.)*)'" dq_re='^(([^"\\]|\\.)*)"'
  (( ${#s} > 4096 )) && { printf '%s' "$s"; return; }
  while [[ $s == *[\\\'\"]* ]]; do
    pre=${s%%[\\\'\"]*}; out+=$pre; s=${s:${#pre}}; c=${s:0:1}; ansi=0
    case $c in
      '\') out+=${s:0:2}; s=${s:2} ;;
      "'")
        [[ $pre == *'$' ]] && ansi=1
        rest=${s:1}
        if (( ansi )); then
          [[ $rest =~ $sq_re ]] || { printf '%s' "$1"; return; }
          s=${rest:${#BASH_REMATCH[0]}}
        else
          [[ $rest == *"'"* ]] || { printf '%s' "$1"; return; }
          s=${rest#*\'}
        fi
        out+="''" ;;
      '"')
        rest=${s:1}
        [[ $rest =~ $dq_re ]] || { printf '%s' "$1"; return; }
        [[ ${BASH_REMATCH[1]} == *'$('* || ${BASH_REMATCH[1]} == *'`'* ]] && { printf '%s' "$1"; return; }
        s=${rest:${#BASH_REMATCH[0]}}
        out+='""' ;;
    esac
  done
  printf '%s' "$out$s"
}
# strip_quoted_heredocs CMD: CMD without the bodies of heredocs whose delimiter is quoted (the delimiter line included). The
# opener line stays. Unquoted bodies are kept (backticks run there) but are never parsed for openers. A line with more than
# one << keeps all its bodies. Any quote, backtick or # outside a body disables later stripping (bad), so it cannot be gamed.
strip_quoted_heredocs() {
  local line c d= dash= qb= out= IFS= bad= pre post q ok
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ -n $d ]]; then
      c=$line
      if [[ -n $dash ]]; then c=${line#"${line%%[!$'\t']*}"}; fi
      if [[ $c == "$d" ]]; then d=; fi
      [[ -n $qb ]] || out+=$line$'\n'
      continue
    fi
    out+=$line$'\n'
    c=${line//<</}
    if (( ${#line} - ${#c} == 2 )) && [[ $line =~ $HDO_RE ]]; then
      pre=${line%%"${BASH_REMATCH[0]}"*}
      post=${line#*"${BASH_REMATCH[0]}"}
      q=${BASH_REMATCH[3]}; ok=1
      if [[ -n $q && $q != \\ ]]; then
        if [[ $post == "$q"* ]]; then post=${post:1}; else ok=0; fi
      fi
      if (( ok )) && [[ -z $bad && $post != [[:alnum:]_\'\"\\]* && $pre$post != *[\"\'\`#]* ]]; then
        d=${BASH_REMATCH[4]}; dash=${BASH_REMATCH[2]}; qb=$q
      fi
      [[ $pre$post != *[\"\'\`#]* ]] || bad=1
    elif [[ $line == *[\"\'\`#]* ]]; then
      bad=1
    fi
  done <<<"$1"
  printf '%s' "$out"
}
# guard_unq STRING: approximates the unquoted shell word (issue 17) so quoted or backslash-split script names reach the
# reset, phase and learning regexes. Backslash-newline is removed, an escaped separator becomes _, then $ ' " and backslashes go.
guard_unq() { local s=$1; s=${s//$'\\\n'/}; s=${s//\\[[:space:];&|()\`]/_}; s=${s//[\$\\\'\"]/}; printf '%s' "$s"; }
# Bash guards (spec Requirement 12). Child: push, remote mutation, reset, phase and learning. Main thread: tests and reset.
bash_guard() {
  local cmd=$1 who=$2 lc re seg ps
  if [[ $who == child ]]; then
    [[ $cmd =~ $PUSH_RE ]] && deny 'subagents may not git push; the main thread pushes'
    lc=${cmd,,}
    for re in "${REMOTE_RES[@]}"; do [[ $lc =~ $re ]] && deny 'subagents may not mutate remotes (git remote, gh pr/release/api writes, remote ref deletion)'; done
    while IFS= read -r seg; do
      [[ $seg =~ $GH_API_RE && $seg =~ $GH_BODY_RE && ! $seg =~ $GH_GET_RE ]] && deny 'subagents may not mutate remotes (gh api with a body flag implies POST; add -X GET for reads)'
    done <<<"$(split_segments "$lc")"
    [[ $cmd =~ $RESET_RE || $(guard_unq "$cmd") =~ $RESET_RE ]] && deny 'subagents may not run compas reset'
    # A continuation anywhere disables heredoc stripping for phase (fail-closed).
    ps=$cmd; [[ $cmd == *"\\"$'\n'* ]] || ps=$(strip_quoted_heredocs "$cmd")
    [[ $ps =~ $PHASE_RE || $(guard_unq "$ps") =~ $PHASE_RE ]] && deny 'subagents may not change the plan phase'
    [[ $cmd =~ $LEARN_RE || $(guard_unq "$cmd") =~ $LEARN_RE ]] && deny 'subagents may not record learning'
  else
    [[ $(strip_q "$cmd") =~ $TEST_RE ]] && deny 'main thread may not run tests; dispatch a Student'
    [[ $cmd =~ $RESET_RE || $(guard_unq "$cmd") =~ $RESET_RE ]] && deny 'compas reset is human-only; run it from a shell outside Claude'
  fi
  return 0
}
# child_dispatch: an Agent call from a subagent. Its grade comes from the entry the transcript label names (spec Req 4).
# A labelled call (prompt marker present) must match that label and sit in an execute entry. Writes no state.
child_dispatch() {
  local ttype model lab tp L ph rank want
  [[ $(jq -r '.tool_input | type' <<<"$payload") == object ]] || track_deny '' 'child Agent call needs an object tool_input'
  jget ttype 'if (.tool_input.subagent_type | type) == "string" then .tool_input.subagent_type else "" end'
  jget model 'if (.tool_input.model | type) == "string" then .tool_input.model else "" end'
  case $ttype in
    Explore|feelings|Plan) track_deny '' 'subagent may not call Explore, feelings or Plan; recon is main-thread only' ;;
    logic) ;;
    *) track_deny '' 'subagent Agent calls are limited to logic Students at or below the session grade' ;;
  esac
  case $model in haiku) want=0 ;; sonnet) want=1 ;; opus) want=2 ;; *) track_deny '' 'subagent model must be haiku, sonnet or opus' ;; esac
  # Ordered child path (spec Requirements 4 and 6, re-gate 11): transcript label, state presence and validity, unknown label,
  # malformed marker, prompt-label mismatch, entry, phase, ladder. The malformed-marker check is not a pre-check: it runs
  # only after the transcript and the state have decided, so a malformed marker never pre-empts another denial.
  # The transcript is resolved before any state is read, so an absent or corrupt state with an unresolved transcript
  # still names TRACK: (unresolved) and the known labels (re-gate 10).
  L=$pre_lab
  [[ -n $L ]] || track_deny '' 'child call has no resolvable transcript label (transcript_path absent, unreadable, outside the root, or without a TRACK marker)'
  need_state "$L"
  [[ $(jq -r --arg l "$L" '.tracks | has($l)' "$state") == true ]] || track_deny "$L" 'unknown transcript label'
  lab=$(prompt_marker)
  [[ $lab != '!invalid' ]] || track_deny "$L" 'the child TRACK marker is not an exact valid label line'
  [[ -z $lab || $lab == "$L" ]] || track_deny "$L" 'child prompt label does not match its transcript label'
  ph=$(jq -r --arg l "$L" '.tracks[$l].phase' "$state")
  if [[ -n $lab && $ph != execute ]]; then track_deny "$L" "child call is refused: its entry is in phase $ph, not execute"; fi
  rank=$(jq -r --arg l "$L" '.tracks[$l].strikes | if . > 2 then 2 else . end' "$state")
  ((want <= rank)) || track_deny "$L" 'subagent model is above the grade of this track (strikes 0 = haiku, 1 = sonnet, 2+ = opus)'
  exit 0
}
# main_dispatch: an Agent call from the main thread. The label's entry decides (spec Requirement 3). Marker present and
# strikes 3+ quarantine the label at this dispatch (marker written first, fail closed). An allowed dispatch closes an open FAIL.
main_dispatch() {
  local lab ttype model pr ro dec known reg ph nx fnd fmsg self rs
  [[ $(jq -r '.tool_input | type' <<<"$payload") == object ]] || track_deny '' 'Agent call needs an object tool_input'
  jget ttype 'if (.tool_input.subagent_type | type) == "string" then .tool_input.subagent_type else "" end'
  jget model 'if (.tool_input.model | type) == "string" then .tool_input.model else "" end'
  jget pr 'if (.tool_input.prompt | type) == "string" then .tool_input.prompt else "" end'
  lab=$(prompt_marker)
  [[ -n $lab ]] || track_deny '' 'the first non-blank line of the prompt must be TRACK: <label> (no marker found)'
  [[ $lab != '!invalid' ]] || track_deny '' 'the TRACK marker must be exactly TRACK: <label> with a valid label'
  need_state "$lab"
  known=$(jq -r --arg l "$lab" '.tracks | has($l)' "$state")
  # Auto-register (i38): an unknown label is registered at explore only by a main-thread Explore haiku or a READ-ONLY Teacher
  # dispatch (no --write, no --background). Any other unknown label is refused here, before any lock or write.
  reg=false
  if [[ $known != true ]]; then
    if [[ $ttype == Explore && $model == haiku ]] || [[ $ttype == "$TEACHER_TYPE" && $pr == *READ-ONLY* && $pr != *--write* && $pr != *--background* ]]; then
      reg=true
    else
      dispatch_refuse "$lab" 'dispatch refused: unknown label' 'dispatch Explore haiku (or the Teacher with READ-ONLY) on this TRACK to register or advance it'
    fi
  fi
  # The label lock is taken before the marker check and held to exit (spec Requirement 5, Locking): the check, any marker
  # write and the state save all decide under it.
  label_lock "$lab" || track_deny "$lab" 'label lock not taken; state unchanged'
  [[ ! -e $state_dir/quarantine/$lab.json ]] || track_deny "$lab" 'the label is quarantined (marker exists); a human reset is required'
  # A fresh explore entry always allows both registering dispatch kinds, so registering before the decision cannot persist a refused label.
  if [[ $reg == true ]]; then
    apply --arg l "$lab" '.[0] | .tracks[$l] = {phase: "explore", explored: false, planned: false, executed: false, strikes: 0, recon_pending: false, plan_pending: false, last_fail: null}'
  fi
  ro=false; [[ $pr == *READ-ONLY* && $pr != *--write* && $pr != *--background* ]] && ro=true
  dec=$(jq -r --arg l "$lab" --arg t "$ttype" --arg m "$model" --arg tk "$TEACHER_TYPE" --argjson ro "$ro" '
    .tracks[$l] as $e
    | if $e.strikes >= 3 then "quarantine"
      elif $e.phase == "quarantine" then "deny"
      elif $e.phase == "done" and $t == "Explore" and $m == "haiku" then "restart"
      elif ($e.phase == "explore" or $e.phase == "verify") and $t == "Explore" and $m == "haiku" then "allow"
      elif $e.phase == "execute" and $t == "logic" and $m == (if $e.strikes == 0 then "haiku" elif $e.strikes == 1 then "sonnet" else "opus" end) then "allow"
      elif ($e.phase == "plan" or $e.phase == "grade") and $t == $tk and $ro then "allow"
      elif $e.phase == "explore" and $t == $tk and $ro then "allow"
      elif ($e.phase | IN("explore","plan","execute","verify","grade","done")) and $t == "feelings" and $ro then "advise"
      else "deny" end' "$state" 2>/dev/null) || track_deny "$lab" 'bad compas state'
  case $dec in
    quarantine)
      fnd=$(jq -r --arg l "$lab" '.tracks[$l].last_fail.findings | if type == "string" then gsub("[\\r\\n]"; " ") else "" end' "$state" 2>/dev/null) || fnd=
      if [[ -n $fnd ]]; then fmsg="findings: $fnd"; else fmsg='findings: no findings stored; read the last Teacher grade in the session transcript'; fi
      self=$(realpath -- "$0" 2>/dev/null) || self=$0
      # A path that %q writes with $'...' (control characters) is not a path the guard can match: print a placeholder.
      rs=$(printf '%q' "$self"); case $rs in *"\$'"*) rs=/PATH/TO/compas.sh ;; esac
      write_marker "$lab" || track_deny "$lab" 'quarantine marker not written; state unchanged'
      apply --arg l "$lab" '.[0] | .tracks[$l].phase = "quarantine" | if (.tracks[$l].last_fail | type) == "object" then .tracks[$l].last_fail.open = false else . end'
      track_deny "$lab" "reached $QUARANTINE_STRIKES strikes: quarantined at this dispatch (human reset required); $fmsg; run from a shell outside Claude: $rs reset --session $(printf '%q' "$sid") --track $(printf '%q' "$lab"); after reset the entry restarts at explore, strikes 0, and the next dispatch is Explore haiku" ;;
    allow)
      apply --arg l "$lab" '.[0] | if (.tracks[$l].last_fail | type) == "object" then .tracks[$l].last_fail.open = false else . end'
      exit 0 ;;
    advise)
      # Feelings recon is advisory: it writes no state (no FAIL is closed, no phase moves), so learning stays available.
      exit 0 ;;
    restart)
      apply --arg l "$lab" '.[0] | .tracks[$l] |= (.phase = "explore" | .explored = false | .planned = false | .executed = false | .strikes = 0 | .recon_pending = false) | if (.tracks[$l].last_fail | type) == "object" then .tracks[$l].last_fail.open = false else . end'
      exit 0 ;;
    *) [[ $ttype != Plan ]] || track_deny "$lab" "$RETIRED_MSG"
      ph=$(jq -r --arg l "$lab" '.tracks[$l].phase' "$state")
      case $ph in
        explore) nx='dispatch Explore haiku (or the Teacher with READ-ONLY) on this TRACK to advance it' ;;
        plan) nx='dispatch the Teacher with READ-ONLY on this TRACK to write the plan' ;;
        execute) nx='dispatch a logic Student at the strikes tier (haiku, then sonnet, then opus) on this TRACK' ;;
        verify) nx='dispatch Explore haiku on this TRACK to verify' ;;
        grade) nx='dispatch the Teacher with READ-ONLY on this TRACK' ;;
        done) nx='dispatch Explore haiku on this TRACK to restart it' ;;
        *) nx='a human reset is required for this quarantined TRACK' ;;
      esac
      dispatch_refuse "$lab" "dispatch refused: this subagent type and model are not allowed in this entry's phase and strikes state" "$nx" ;;
  esac
}
# do_pretool: PreToolUse gate. Child and main-thread Agent/Task are gated per track; Bash guards apply to both;
# Write-type tools are denied for the main thread only.
do_pretool() {
  local who tool cmd
  who=$(jq -r 'if (.agent_id | type) == "string" and (.agent_id | length) > 0 then "child" else "main" end' <<<"$payload")
  jget tool 'if (.tool_name | type) == "string" then .tool_name else "" end'
  # An Agent-like call (tool name starting Agent or Task, even with a trailing newline) is a dispatch: its track label is
  # resolved from the payload BEFORE the session lock (Teacher gate 14), so every refusal on this path names TRACK and the
  # known labels. A child's label is its transcript label; the main thread's is its prompt marker (empty when absent or invalid).
  if [[ $tool == Agent* || $tool == Task* ]]; then
    agent_ctx=1
    if [[ $who == child ]]; then
      pre_lab=$(compas_transcript_label "$(payload_str transcript_path)")
    else
      pre_lab=$(prompt_marker); [[ $pre_lab != '!invalid' ]] || pre_lab=
    fi
  fi
  # A tool name is a plain identifier; "Agent\n" must not slip past the Agent gate (re-gate 7).
  [[ -z $tool || $tool =~ ^[A-Za-z0-9_:.-]+$ ]] || agent_deny "bad payload: tool_name must be a plain tool name"
  if ! [[ $sid =~ ^[A-Za-z0-9_-]{1,128}$ ]]; then
    if [[ $tool == Agent || $tool == Task ]]; then track_deny '' 'invalid session id; no compas state can be read'; fi
    deny 'invalid session id'
  fi
  case $tool in
    Agent|Task)
      open_session
      # No state is read here: each dispatch resolves its label (or transcript) first and then reads the state, so every
      # denial names TRACK and the known labels (spec Requirements 3 and 4; re-gate 10).
      if [[ $who == child ]]; then child_dispatch; else main_dispatch; fi
      exit 0 ;;
    Bash)
      jget cmd 'if (.tool_input.command | type) == "string" then .tool_input.command else "" end' || cmd=
      bash_guard "$cmd" "$who"
      exit 0 ;;
    Write|Edit|MultiEdit|NotebookEdit)
      if [[ $who == main ]]; then deny "main thread may not $tool; dispatch a Student"; fi
      exit 0 ;;
    *) exit 0 ;;
  esac
}
# do_stop: SubagentStop. The transcript label of the stop names the entry it moves (spec Requirement 6). An unresolved or
# unknown label changes nothing. Teacher verdicts: last message line, else the validated transcript handback.
do_stop() {
  local agent tp L ph msgv hv v= before after fnd=
  open_session
  jget agent 'if (.agent_type | type) == "string" then .agent_type else "" end'
  tp=$(payload_str agent_transcript_path)
  L=$(compas_transcript_label "$tp")
  if [[ -z $L ]]; then stop_note ''; fi
  if [[ ! -e $state ]]; then stop_note "$L"; fi
  need_state "$L"
  if [[ $(jq -r --arg l "$L" '.tracks | has($l)' "$state") != true ]]; then stop_note "$L"; fi
  ph=$(jq -r --arg l "$L" '.tracks[$l].phase' "$state")
  if [[ $agent == "$TEACHER_TYPE" && ( $ph == grade || $ph == plan ) ]]; then
    # A message carrying a decoded NUL is not a verdict source at all (its exemption from the payload check only keeps the
    # fail-closed cases at rc 0); the handback below still decides.
    msgv=$(jq -r '(.last_assistant_message | if type == "string" and (contains("\u0000") | not) then (split("\n") | map(select(test("^\\s*$") | not)) | (last // "") | sub("\r$"; "")) else "" end) | if . == "VERDICT: PASS" or . == "VERDICT: FAIL" then . else "" end' <<<"$payload")
    if [[ -n $msgv ]]; then
      v=$msgv
    else
      hv=$(compas_handback_verdict "$tp")
      case $hv in PASS) v="VERDICT: PASS" ;; FAIL) v="VERDICT: FAIL" ;; esac
    fi
  fi
  # The transition is computed first and written only when it changes the entry (re-gate 11, spec Requirement 6): a no-op
  # stop leaves the state file's bytes, inode and mtime alone. A Teacher stop in grade with no verdict prints the Teacher note.
  local STOP_F='.[0] as $s | $s.tracks[$l] as $e
    | (if $e.phase == "explore" and $at == "Explore" then $e + {explored: true, phase: "plan", recon_pending: false}
       elif $e.phase == "plan" and $at == $tk and $v == "VERDICT: PASS" then $e + {planned: true, phase: "execute", recon_pending: false}
       elif $e.phase == "execute" and $at == "logic" then $e + {executed: true, phase: "verify", recon_pending: false}
       elif $e.phase == "verify" and $at == "Explore" then $e + {phase: "grade", recon_pending: false}
       elif $e.phase == "grade" and $at == $tk and $v == "VERDICT: PASS" then $e + {phase: "done", strikes: 0, last_fail: null}
       elif $e.phase == "grade" and $at == $tk and $v == "VERDICT: FAIL" then $e + {phase: "execute", executed: false, strikes: ($e.strikes + 1), last_fail: {class: "counted", open: true, findings: $f}}
       else $e end) as $n
    | $s | .tracks[$l] = $n'
  # Findings (FAIL only): the non-blank lines of the bounded (2 KiB) message minus its VERDICT line, joined to one line; a
  # message with a NUL is not a source, and no message gives "". Control characters are stripped (a tab becomes a space, the
  # rest are dropped), and so are C1 controls (U+0080-U+009F) and U+2028/U+2029 line and paragraph separators, so the stored
  # and printed findings carry none. The verdict rule above is unchanged.
  if [[ $v == "VERDICT: FAIL" ]]; then
    fnd=$(jq -j '(.last_assistant_message | if type == "string" and (contains("\u0000") | not) then . else "" end)' <<<"$payload" 2>/dev/null \
      | head -c 2048 | iconv -c -f UTF-8 -t UTF-8 2>/dev/null \
      | jq -Rrs '[split("\n")[] | gsub("\t"; " ") | gsub("[\\x00-\\x1f\\x7f\\x{80}-\\x{9f}\\x{2028}\\x{2029}]"; "") | select(test("\\S") and (test("^\\s*VERDICT: (PASS|FAIL)\\s*$") | not))] | join(" ")' 2>/dev/null) || fnd=
  fi
  before=$(jq -c --arg l "$L" '.tracks[$l]' "$state")
  after=$(jq -c -s --arg l "$L" --arg at "$agent" --arg v "$v" --arg tk "$TEACHER_TYPE" --arg f "$fnd" "$STOP_F | .tracks[\$l]" "$state") \
    || deny 'state transition'
  if [[ $before == "$after" ]]; then
    if [[ $agent == "$TEACHER_TYPE" && $ph == grade && -z $v ]]; then
      note 'grade-phase Teacher stop yielded no VERDICT line; state unchanged'
    else
      note "stop: no transition for $L in phase $ph; state unchanged"
    fi
    exit 0
  fi
  apply --arg l "$L" --arg at "$agent" --arg v "$v" --arg tk "$TEACHER_TYPE" --arg f "$fnd" "$STOP_F"
  exit 0
}
# stale_unquarantined FILE: true when FILE is older than 30 days and has no quarantined entry (top level or per track).
stale_unquarantined() {
  [[ -n $(find "$1" -maxdepth 0 -type f ! -newermt '30 days ago' 2>/dev/null) ]] || return 1
  jq -e -s 'length == 1 and (.[0] | type) == "object" and ([.[0].phase] + [(.[0].tracks // {}) | .[]? | .phase] | any(. == "quarantine") | not)' "$1" >/dev/null 2>&1
}
# do_session_start: prunes stale unquarantined sessions (30 days, each under its own session lock; the current session's
# lock is already held), then ensures this session's state (validated, imported from a legacy state, or created).
do_session_start() {
  local old ob
  while IFS= read -r -d '' old; do
    if [[ $old == "$state" ]]; then
      if stale_unquarantined "$old"; then rm -f -- "$old" || deny 'cleanup'; fi
      continue
    fi
    ob=${old##*/}
    { exec 7>"$state_dir/${ob%.json}.lock"; } 2>/dev/null || continue
    if flock -n -x 7; then
      if stale_unquarantined "$old"; then rm -f -- "$old" || deny 'cleanup'; fi
    fi
    exec 7>&-
  done < <(find "$state_dir" -maxdepth 1 -type f -name '*.json' ! -newermt '30 days ago' -print0)
  ensure_state
  exit 0
}
# do_phase: Maintainer phase selection per label. New label: execute at strikes 0. Existing label: clears recon/plan pending.
# A quarantined entry or an existing marker refuses the phase (exit 2, state unchanged).
do_phase() {
  ensure_state || exit 0
  # A quarantined entry is refused from the session state alone: nothing is written and no lock directory is created.
  if [[ $(jq -r --arg l "$label" '.tracks[$l].phase // ""' "$state") == quarantine ]]; then deny "phase refused for '$label' (quarantined)"; fi
  # The state-directory guard is always taken: every marker writer or remover takes it first, so the marker check below
  # cannot race them even while quarantine/ does not exist. The per-label lock is added when quarantine/ exists (phase
  # must not create that directory: committed case "rejected labels create no quarantine dir").
  dir_lock || deny "phase: state lock not taken; state unchanged"
  if [[ -d $state_dir/quarantine ]]; then
    label_lock "$label" || deny "phase: label lock for $label not taken; state unchanged"
  fi
  if [[ -e $state_dir/quarantine/$label.json ]]; then deny "phase refused for '$label': a quarantine marker exists (human reset required)"; fi
  if [[ $(jq -r --arg l "$label" '.tracks | has($l)' "$state") == true ]]; then
    if [[ $(jq -r --arg l "$label" '.tracks[$l].phase' "$state") == quarantine ]]; then deny "phase refused for '$label' (quarantined)"; fi
    apply --arg l "$label" '.[0] | .tracks[$l].recon_pending = false | .tracks[$l].plan_pending = false'
  else
    apply --arg l "$label" '.[0] | .tracks[$l] = {phase: "execute", explored: false, planned: false, executed: false, strikes: 0, recon_pending: false, plan_pending: false, last_fail: null}'
  fi
  exit 0
}
# do_reset: human-only. Removes the marker(s) first (a failed removal denies with the state untouched), then resets the
# entry (or every entry) to explore at strikes 0 with flags false and last_fail null.
do_reset() {
  local L
  ensure_state || deny 'legacy state not importable; reset refused'
  if [[ -n $havetrack ]]; then
    if [[ $(jq -r --arg l "$track" '.tracks | has($l)' "$state") != true ]]; then
      # An absent label gains no entry. A marker left for it is still removed, under its label lock; nothing else changes.
      [[ -e $state_dir/quarantine/$track.json ]] || deny "reset: unknown label $track; known labels: $(known_labels)"
      label_lock "$track" || deny "reset: label lock for $track not taken; state unchanged"
      rm -f -- "$state_dir/quarantine/$track.json" || deny "reset: quarantine marker for $track not removed; state unchanged"
      exit 0
    fi
    label_lock "$track" || deny "reset: label lock for $track not taken; state unchanged"
    rm -f -- "$state_dir/quarantine/$track.json" || deny "reset: quarantine marker for $track not removed; state unchanged"
    apply --arg l "$track" '.[0] | .tracks[$l] = (.tracks[$l] + {phase: "explore", explored: false, planned: false, executed: false, strikes: 0, recon_pending: false, plan_pending: false, last_fail: null})'
  else
    # Every label lock is held (hold_lock keeps each descriptor open) until the save and exit. Labels are locked in sorted
    # order, so two sessions naming the same labels in different orders cannot deadlock.
    while IFS= read -r L; do
      hold_lock "$L" || deny "reset: label lock for $L not taken; state unchanged"
      rm -f -- "$state_dir/quarantine/$L.json" || deny "reset: quarantine marker for $L not removed; state unchanged"
    done < <(jq -r '.tracks | keys_unsorted[]' "$state" | LC_ALL=C sort)
    apply '.[0] | .tracks |= with_entries(.value |= (. + {phase: "explore", explored: false, planned: false, executed: false, strikes: 0, recon_pending: false, plan_pending: false, last_fail: null}))'
  fi
  exit 0
}
# do_learning: reverses exactly one strike for an open counted FAIL on a label (spec Requirement 13). Exit 1 with a note
# when the label is invalid or unknown, quarantined (marker or entry), or has no open FAIL. A repeat is exit 0, no change.
do_learning() {
  local cls
  if ! valid_label "$label"; then note "learning: [$label] is not a valid label; no change"; exit 1; fi
  if [[ ! -e $state ]]; then note 'learning: no compas state for this session; no change'; exit 1; fi
  need_state "$label"
  if [[ $(jq -r --arg l "$label" '.tracks | has($l)' "$state") != true ]]; then note "learning: unknown label $label; known labels: $(known_labels); no change"; exit 1; fi
  label_lock "$label" || deny "learning: label lock for $label not taken; state unchanged"
  if [[ -e $state_dir/quarantine/$label.json || $(jq -r --arg l "$label" '.tracks[$l].phase' "$state") == quarantine ]]; then
    note "learning: $label is quarantined; a human reset is required; no change"; exit 1
  fi
  cls=$(jq -r --arg l "$label" '.tracks[$l].last_fail | if type == "object" and .open == true then .class else "" end' "$state")
  if [[ -z $cls ]]; then note "learning: no open FAIL for $label; no change"; exit 1; fi
  if [[ $cls != learning ]]; then
    apply --arg l "$label" '.[0] | .tracks[$l].strikes = (if .tracks[$l].strikes > 0 then .tracks[$l].strikes - 1 else 0 end) | .tracks[$l].last_fail = {class: "learning", open: true}'
  fi
  jq -r --arg l "$label" '.tracks[$l].strikes' "$state"
  exit 0
}

# ---- dispatch -------------------------------------------------------------------------------------------------------
case $sub in
  pretool) do_pretool ;;
  subagent-stop) do_stop ;;
  session-start) open_session; do_session_start ;;
  init) open_session; ensure_state; exit 0 ;;
  phase) open_session; do_phase ;;
  reset) open_session; do_reset ;;
  learning) open_session; do_learning ;;
esac
exit 0
