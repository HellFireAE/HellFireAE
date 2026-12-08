#!/usr/bin/env bash
# Hook router. Verified live payload fields: session_id, cwd, agent_id, agent_type,
# last_assistant_message, hook_event_name, tool_name, tool_input.
# Two-tier model (ADR 0018; supersedes router-relevant parts of ADR 0016). Main thread = Maintainer:
# state router, track manager, git/PR owner; no source edits, no test runs (Bash test commands denied).
# Agent/Task are gated by phase:
#   explore: Explore(haiku) recon -> plan: Plan(opus) recon (main-thread, read-only; Teacher is NOT allowed here)
#   -> execute: Student (general-purpose|claude, model haiku/sonnet/opus by strikes) -> verify: Explore(haiku)
#   -> grade: Teacher (read-only, ends with a bare VERDICT line) -> done.
#   Recon fallback (Gap B, main thread only): general-purpose(haiku) with READ-ONLY in the prompt is allowed in
#   explore, verify and done (done restarts to explore) when Explore is unavailable; it sets recon_pending, and only
#   a general-purpose stop with recon_pending advances explore -> plan or verify -> grade. READ-ONLY is a prompt convention, not a sandbox.
#   Plan fallback (main thread only): general-purpose(opus) with READ-ONLY in the prompt is allowed in plan when Plan is
#   unavailable; it reuses recon_pending, and only a general-purpose stop with recon_pending advances plan -> execute (planned).
# 3 consecutive FAILs on one phase -> quarantine (all main-thread Agent/Task denied). Human recovery: reset.
# Gap C: that quarantine also writes $ROUTER_STATE_DIR/quarantine/<sha256 of the canonical git root of the payload cwd>.json
# (cwd itself outside git). A main-thread Agent/Task is denied while that marker exists, whatever the session state says;
# session-start and init of a new state start in quarantine while it exists; a quarantined state is never overwritten by
# session-start. Reset removes the cwd repo's marker first, then clears the session state from any cwd.
# Child (subagent) callers: Agent/Task only for general-purpose|claude at or below the session grade (Gap A, read-only:
# strikes 0 = haiku, 1 = sonnet, 2+ = opus; missing state = 0); Explore and Plan denied; git push/send-pack, remote mutation (git remote add|set-url|..., gh pr merge|close|create|review,
# gh release create, gh api mutating methods or body flags without explicit -X GET, remote branch/ref deletion) and router reset|phase
# denied (best-effort).
# Quarantine is per plan_phase (set with 'router.sh phase [--session <sid>] <label>'): 3 consecutive FAILs on one label quarantine; changing label resets strikes.
# Teacher calls (grade phase only) are refused unless the prompt contains READ-ONLY and neither --write nor
# --background. Codex runs outside Claude hooks, so this guards against mistakes, not a sandbox.
TEACHER_TYPE="codex:codex-rescue"
QUARANTINE_STRIKES=3
# Command-position prefix: start of line or after ; & | ( or backtick, then optional wrappers and path.
CMDPOS='(^|[;&|(`][[:space:]]*)([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*((env|exec|npx|bunx|sudo|ddev|bash|sh)[[:space:]]+)*([^[:space:];&|]*/)?'
# Main-thread test runs (best-effort): test scripts, npm/pnpm/yarn/bun test, common runners.
TEST_RE="${CMDPOS}((bash|sh|zsh)[[:space:]]+[^[:space:];&|]*\\.test\\.sh|(npm|pnpm|yarn|bun)[[:space:]]+(run[[:space:]]+)?test[^[:space:];&|)\`]*|(pytest|phpunit|jest|vitest|mocha|bats)([[:space:];&|)\`]|\$)|(make|gmake)[[:space:]]+test([[:space:];&|)\`]|\$)|(go|cargo)[[:space:]]+test([[:space:];&|)\`]|\$)|(python3?|php)[[:space:]]+-m[[:space:]]+(pytest|unittest)([[:space:];&|)\`]|\$)|composer[[:space:]]+(run[[:space:]]+)?test([[:space:];&|)\`]|\$))"
# Router reset is human-only: the main thread may not run it.
RESET_RE="${CMDPOS}(router|compas)\\.sh[[:space:]]+reset([[:space:];&|)\`]|\$)"
# Router phase is callable by the Maintainer (main thread) only; subagents may not change the plan phase.
PHASE_RE="${CMDPOS}(router|compas)\\.sh[[:space:]]+phase([[:space:];&|)\`]|\$)"
# Child remote mutation (best-effort; matched on the lowercased command).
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
deny() { echo "router: ${1:-denied}" >&2; exit 2; }
# Split a command into segments on ; & | and newline, ignoring separators inside single or double quotes.
# Backslash escapes the next character outside single quotes. Prints one segment per line.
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
command -v jq >/dev/null || deny 'jq missing'
sub=${1:-}; state_dir=${ROUTER_STATE_DIR:-$HOME/.claude/state/router}
label=${2:-}
rr=false # set true only by the done -> explore recon fallback restart (pretool)
qm=false # set true by pretool when the cwd repo has a quarantine marker (Gap C)
if [[ $sub == phase || $sub == reset ]]; then
  # CLI usage: router.sh phase [--session <sid>] <label> | router.sh reset [--session <sid>].
  # Session id: --session, else a JSON payload with session_id on stdin (hook path),
  # else (stdin is a TTY or empty) env CLAUDE_SESSION_ID.
  shift; cli_sid=; have_sid=; label=; extra=
  while (($#)); do
    case $1 in
      --session) [[ $# -ge 2 ]] || deny '--session needs a value'; cli_sid=$2; have_sid=1; shift 2 ;;
      --session=*) cli_sid=${1#--session=}; have_sid=1; shift ;;
      *) if [[ $sub == phase && -z $label ]]; then label=$1; else extra=1; fi; shift ;;
    esac
  done
  [[ -z $extra ]] || deny "usage: router.sh phase [--session <sid>] <label> | router.sh reset [--session <sid>]"
  payload=
  if [[ -z $have_sid && ! -t 0 ]]; then payload=$(cat) || deny 'cannot read payload'; fi
  if [[ -n $have_sid ]]; then
    payload=$(jq -nc --arg s "$cli_sid" '{session_id:$s}')
  elif [[ -z ${payload//[[:space:]]/} ]]; then
    [[ -n ${CLAUDE_SESSION_ID:-} ]] || deny "no session id for '$sub': pass --session <sid>, set CLAUDE_SESSION_ID, or pipe a JSON payload with session_id on stdin"
    payload=$(jq -nc --arg s "$CLAUDE_SESSION_ID" '{session_id:$s}')
  fi
else
  payload=$(cat) || deny 'cannot read payload'
fi
# Validate exactly one object.
who=$(jq -er -s 'if length != 1 or (.[0]|type) != "object" then error("payload") elif (.[0].agent_id|type)=="string" and (.[0].agent_id|length)>0 then "child" else "main" end' <<<"$payload" 2>/dev/null) || deny 'bad payload'
# Gap A (child Agent/Task, Phase 2): general-purpose|claude at or below the session grade. Phase-agnostic. Reads strikes
# read-only (no init, no write); a missing state file or session_id is strikes 0; unreadable state fails closed.
# Never classified as the Gap B recon fallback (that rule is main-thread only).
child_agent_gate() {
  local t m sid strikes rank want
  [[ $(jq -r '.tool_input|type' <<<"$payload") == object ]] || deny 'child Agent call needs an object tool_input'
  t=$(jq -r 'if (.tool_input.subagent_type|type)=="string" then .tool_input.subagent_type else "" end' <<<"$payload")
  m=$(jq -r 'if (.tool_input.model|type)=="string" then .tool_input.model else "" end' <<<"$payload")
  sid=$(jq -r 'if (.session_id|type)=="string" then .session_id else "" end' <<<"$payload")
  case $t in
    Explore|Plan) deny 'subagents may not call Explore or Plan; recon is main-thread only' ;;
    general-purpose|claude) ;;
    *) deny 'subagent Agent calls are limited to general-purpose or claude Students at or below the session grade (haiku, sonnet, opus)' ;;
  esac
  strikes=0
  if [[ $sid =~ ^[A-Za-z0-9_-]{1,128}$ && -f $state_dir/$sid.json ]]; then
    strikes=$(jq -er -s 'if length == 1 and (.[0]|type) == "object" and (.[0].strikes|type) == "number" and .[0].strikes >= 0 and (.[0].strikes|floor) == .[0].strikes then (if .[0].strikes > 2 then 2 else .[0].strikes end) else error("state") end' "$state_dir/$sid.json" 2>/dev/null) || deny 'session state unreadable'
  fi
  rank=$((strikes > 2 ? 2 : strikes))
  case $m in haiku) want=0 ;; sonnet) want=1 ;; opus) want=2 ;; *) deny 'subagent model must be haiku, sonnet or opus' ;; esac
  ((want <= rank)) || deny 'subagent model is above the session grade (strikes 0 = haiku, 1 = sonnet, 2+ = opus)'
  return 0
}
if [[ $sub == pretool ]]; then
  if [[ $who == child ]]; then
    ctool=$(jq -r 'if (.tool_name|type)=="string" then .tool_name else "" end' <<<"$payload")
    if [[ $ctool == Agent || $ctool == Task ]]; then child_agent_gate; exit 0; fi
    # Best-effort: students never push; main thread owns push. Not a security boundary.
    # Unparseable tool_input (non-object) -> empty command on purpose: fail-open is intended best-effort.
    cmd=$(jq -r 'if .tool_name=="Bash" and (.tool_input.command|type)=="string" then .tool_input.command else "" end' <<<"$payload" 2>/dev/null || cmd="")
    push_re='(^|[[:space:];&|(`"'\''/])git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+(push|send-pack)([[:space:];&|)`"'\'']|$)'
    [[ $cmd =~ $push_re ]] && deny 'subagents may not git push; the main thread pushes'
    lc=${cmd,,}
    for re in "${REMOTE_RES[@]}"; do [[ $lc =~ $re ]] && deny 'subagents may not mutate remotes (git remote, gh pr/release/api writes, remote ref deletion)'; done
    # gh api with a body flag (-f/-F/--field/--raw-field/--input) defaults to POST unless -X/--method GET is explicit.
    while IFS= read -r seg; do
      [[ $seg =~ $GH_API_RE && $seg =~ $GH_BODY_RE && ! $seg =~ $GH_GET_RE ]] && deny 'subagents may not mutate remotes (gh api with a body flag implies POST; add -X GET for reads)'
    done <<<"$(split_segments "$lc")"
    [[ $cmd =~ $RESET_RE ]] && deny 'subagents may not run router reset'
    [[ $cmd =~ $PHASE_RE ]] && deny 'subagents may not change the plan phase'
    exit 0
  fi
  tool=$(jq -r 'if (.tool_name|type)=="string" then .tool_name else "" end' <<<"$payload")
  if [[ $tool == Bash ]]; then
    # Main-thread Bash is allowed (git, conductor, reads) except test runs and router reset (best-effort).
    cmd=$(jq -r 'if (.tool_input.command|type)=="string" then .tool_input.command else "" end' <<<"$payload" 2>/dev/null) || cmd=""
    [[ $cmd =~ $TEST_RE ]] && deny 'main thread may not run tests; dispatch a Student'
    [[ $cmd =~ $RESET_RE ]] && deny 'router reset is human-only; run it from a shell outside Claude'
    exit 0
  fi
  case $tool in Agent|Task|Write|Edit|MultiEdit|NotebookEdit) ;; *) exit 0 ;; esac
fi
sid=$(jq -r 'if (.session_id|type)=="string" then .session_id else "" end' <<<"$payload")
[[ $sid =~ ^[A-Za-z0-9_-]{1,128}$ ]] || deny 'invalid session id'
state=$state_dir/$sid.json
cwd=$(jq -r 'if (.cwd|type)=="string" and (.cwd|length)>0 then .cwd else empty end' <<<"$payload")
cwd=${cwd:-$PWD}
tier=unknown
if [[ -f $cwd/.claude/repo-tier ]]; then tier=$(<"$cwd/.claude/repo-tier"); [[ -n $tier ]] || tier=unknown; fi
# Gap C: quarantine marker for the payload cwd repo. Sets qfile (marker path) and qroot (canonical repo root).
# Key = sha256 of the canonical physical path (cd -P && pwd -P) of the git toplevel, or of cwd outside git.
qkey() {
  local k
  qroot=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || qroot=$cwd
  qroot=$(cd -P -- "$qroot" 2>/dev/null && pwd -P) || qroot=$cwd
  k=$(printf '%s' "$qroot" | sha256sum) || deny 'quarantine key'
  k=${k%% *}
  [[ ${#k} == 64 ]] || deny 'quarantine key'
  qfile=$state_dir/quarantine/$k.json
}
# Per-repo lock (fd 8) on quarantine/<key>.lock; the caller already holds the session lock (fd 9). Idempotent (rl).
rl=false
repo_lock() {
  $rl && return 0
  mkdir -p "$state_dir/quarantine" || deny 'quarantine marker'
  exec 8>"${qfile%.json}.lock" || deny 'repo lock'
  flock -x 8 || deny 'repo lock'
  rl=true
}
# Writes a fresh explore state to $1, or a quarantined one (strikes QUARANTINE_STRIKES) when the cwd repo has a marker.
# Gap C 6a: the marker read happens under the repo lock (when quarantine/ exists; without it no marker can exist), and
# the caller keeps that lock until the state is saved, so a concurrent reset cannot slip between read and save.
fresh_to() {
  local ph=explore st=0
  qkey
  if [[ -d $state_dir/quarantine ]]; then repo_lock; fi
  if [[ -e $qfile ]]; then ph=quarantine; st=$QUARANTINE_STRIKES; fi
  jq -n --arg tier "$tier" --arg sid "$sid" --arg ph "$ph" --argjson st "$st" '{phase:$ph,explored:false,planned:false,executed:false,repo_tier:$tier,strikes:$st,plan_phase:"",recon_pending:false,session_id:$sid}' >"$1"
}
# Only runs when the state is missing (never on the hot allow path). Releases a repo lock it took itself after the save.
init_state() {
  local tmp had=$rl
  tmp=$(mktemp "$state_dir/.${sid}.XXXXXX") || deny 'temporary file'
  fresh_to "$tmp" || { rm -f "$tmp"; deny 'initial state'; }
  mv -f "$tmp" "$state" || { rm -f "$tmp"; deny 'state write'; }
  if ! $had && $rl; then flock -u 8; exec 8>&-; rl=false; fi
}
# Gap C 6: true when $1 is still an old (30 days) state that is not quarantined. Caller holds that session's lock.
stale_unquarantined() {
  [[ -n $(find "$1" -maxdepth 0 -type f ! -newermt '30 days ago' 2>/dev/null) ]] || return 1
  ! jq -e -s 'length == 1 and (.[0].phase == "quarantine")' "$1" >/dev/null 2>&1
}
# Teacher verdict fallback (issue #16): Teachers may deliver the VERDICT line inside a SubagentHandback
# tool_use (input.message) while last_assistant_message is empty. Prints PASS or FAIL (a validated token, never raw
# transcript text) when the last non-blank line (one trailing CR stripped) of the LAST SubagentHandback tool_use's
# input.message is exactly "VERDICT: PASS|FAIL"; otherwise nothing. If the last handback's message is not a string the
# result is nothing (no fallback to an earlier handback). Never fails.
# Forgery note: agent_transcript_path is supplied in the harness payload; the router cannot correlate the stop with the
# transcript. This is the accepted residual in ADR 0019. As a guard the path must be an absolute regular file inside
# ${ROUTER_TRANSCRIPT_ROOT:-$HOME/.claude/projects} (no ".." segments, symlinks resolved), so an arbitrary file cannot be
# substituted. Paths (and the root) containing a newline, CR or NUL are rejected outright, and realpath/readlink output
# is read with a sentinel so trailing newlines are never silently stripped. The file is opened ONCE on a descriptor; the
# descriptor itself is then validated (resolved via /proc/self/fd by readlink, which inherits it: inside the root, and a
# regular file) and the bounded tail is read from that same descriptor, so a rename/symlink swap after validation cannot
# substitute another file. The name-based -f pre-check stays in front of the open so a FIFO is never opened (an open on a
# FIFO would block). Only the last 1 MiB is read (a cut first line simply fails to parse), via stdin, never argv.
handback_verdict() {
  local tp=$1 root=${ROUTER_TRANSCRIPT_ROOT:-${HOME:-}/.claude/projects} rp rr fp fd nl=$'\n' cr=$'\r'
  [[ -n $tp && -n $root && $tp == /* && $root == /* ]] || return 0
  [[ $tp != *"$nl"* && $tp != *"$cr"* && $root != *"$nl"* && $root != *"$cr"* ]] || return 0
  [[ /$tp/ != */../* && /$tp/ != */./* ]] || return 0
  [[ -f $tp && -r $tp ]] || return 0
  rr=$(realpath -e -- "$root" 2>/dev/null && printf x) || return 0
  rr=${rr%"$nl"x}; [[ $rr == /* && $rr != *"$nl"* ]] || return 0
  rp=$(realpath -e -- "$tp" 2>/dev/null && printf x) || return 0
  rp=${rp%"$nl"x}; [[ $rp == "${rr%/}"/* && $rp != *"$nl"* && -f $rp ]] || return 0
  { exec {fd}<"$tp"; } 2>/dev/null || return 0
  fp=$(readlink -f -- "/proc/self/fd/$fd" 2>/dev/null && printf x) || fp=
  fp=${fp%"$nl"x}
  if [[ $fp != "${rr%/}"/* || $fp == *"$nl"* || ! -f /dev/fd/$fd ]]; then exec {fd}<&-; return 0; fi
  tail -c 1048576 <&"$fd" 2>/dev/null | jq -R -n -r '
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
  exec {fd}<&-
  return 0
}
valid='type == "object" and (.phase | IN("explore","plan","execute","verify","grade","done","quarantine")) and (.explored|type=="boolean") and (.planned|type=="boolean") and (.executed|type=="boolean") and (.repo_tier|type=="string") and (.session_id|type=="string") and (.strikes|type=="number" and . >= 0 and floor == .) and ((.plan_phase // "")|type=="string") and ((has("recon_pending")|not) or (.recon_pending|type=="boolean"))'
case $sub in
  session-start|reset|subagent-stop) ;;
  phase) [[ $label =~ ^[A-Za-z0-9._:-]{1,64}$ ]] || deny 'phase label must match [A-Za-z0-9._:-]{1,64}' ;;
  pretool)
    # Initialize under the same lock used by state transitions.
    mkdir -p "$state_dir" || deny 'state directory'
    exec 9>"$state_dir/$sid.lock" || deny 'lock'
    flock -x 9 || deny 'lock'
    [[ -e $state ]] || init_state
    flock -u 9
    # Gap C: a marker for the cwd repo denies every main-thread Agent/Task, whatever the session state says.
    qkey; if [[ -e $qfile ]]; then qm=true; fi
    # Readers never acquire the lock after initialization.
    result=$(jq -er -s --arg teacher "$TEACHER_TYPE" --arg valid "$valid" --argjson qm "$qm" '
      def readonly_fallback($i): ($i.subagent_type == "general-purpose") and ($i.model == "haiku") and (($i.prompt|type)=="string") and (($i.prompt|contains("READ-ONLY"))==true);
      def plan_fallback($i): ($i.subagent_type == "general-purpose") and ($i.model == "opus") and (($i.prompt|type)=="string") and (($i.prompt|contains("READ-ONLY"))==true);
      if length != 2 or (.[1] | (type != "object" or (.phase | IN("explore","plan","execute","verify","grade","done","quarantine")|not) or (.explored|type!="boolean") or (.planned|type!="boolean") or (.executed|type!="boolean") or (.repo_tier|type!="string") or (.session_id|type!="string") or (.strikes|type!="number" or . < 0 or floor != .) or ((.plan_phase // "")|type!="string") or (has("recon_pending") and (.recon_pending|type!="boolean")))) then error("state") else .[0] as $p | .[1] as $s |
      if ($p.tool_name|type)!="string" then error("tool")
      elif ($p.tool_name | IN("Write","Edit","MultiEdit","NotebookEdit")) then "deny"
      elif ($p.tool_name | IN("Agent","Task")) then $p.tool_input as $i |
        if ($i|type)!="object" or $qm then "deny"
        elif $s.phase == "done" and $i.subagent_type == "Explore" and $i.model == "haiku" then "restart"
        elif $s.phase == "done" and readonly_fallback($i) then "restart_recon"
        elif ($s.phase == "explore" or $s.phase == "verify") and readonly_fallback($i) then "allow_recon"
        elif $s.phase == "plan" and plan_fallback($i) then "allow_plan"
        elif (($s.phase == "explore" or $s.phase == "verify") and $i.subagent_type == "Explore" and $i.model == "haiku")
          or ($s.phase == "execute" and ($i.subagent_type | IN("general-purpose","claude")) and $i.model == (if $s.strikes == 0 then "haiku" elif $s.strikes == 1 then "sonnet" else "opus" end))
          or ($s.phase == "plan" and $i.subagent_type == "Plan" and $i.model == "opus")
          or ($s.phase == "grade" and $i.subagent_type == $teacher and ($i.prompt|type)=="string" and ($i.prompt|contains("READ-ONLY")) and ($i.prompt|contains("--write")|not) and ($i.prompt|contains("--background")|not)) then "allow" else "deny" end
      else "allow" end end' <(printf '%s\n' "$payload") "$state" 2>/dev/null) || deny 'bad state or payload'
    case $result in
      allow) exit 0 ;;
      restart) sub=restart ;;
      restart_recon) sub=restart; rr=true ;;
      allow_recon) sub=recon ;;
      allow_plan) sub=planfb ;;
      *) deny ;;
    esac ;;
  *) deny 'unknown subcommand' ;;
esac
mkdir -p "$state_dir" || deny 'state directory'
exec 9>"$state_dir/$sid.lock" || deny 'lock'
flock -x 9 || deny 'lock'
if [[ $sub != session-start ]]; then
  # reset initialises a missing state only AFTER its marker removal succeeds (see the reset case).
  [[ -e $state || $sub == reset ]] || init_state
  [[ ! -e $state ]] || jq -er -s "length == 1 and (.[0] | $valid)" "$state" >/dev/null 2>&1 || deny 'bad state'
fi
tmp=$(mktemp "$state_dir/router.XXXXXX") || deny 'temporary file'
trap 'rm -f "$tmp"' EXIT
# Teacher grade stop: verdict fallback from the stop's transcript handback. Only read when the phase is grade and the
# message itself has no exact verdict line. hv is only ever PASS, FAIL or empty.
atp=
hv=
if [[ $sub == subagent-stop && $(jq -r '.phase' "$state") == grade && $(jq -r '.agent_type // ""' <<<"$payload") == "$TEACHER_TYPE" ]]; then
  if ! jq -e '.last_assistant_message | if type=="string" then ([split("\n")[] | select(test("^\\s*$")|not)] | last // "" | sub("\r$";"")) else "" end | . == "VERDICT: PASS" or . == "VERDICT: FAIL"' <<<"$payload" >/dev/null 2>&1; then
    # Extracted with jq -j plus a sentinel so a trailing newline in the path is kept (and then rejected), never stripped.
    # jq also maps any path containing a newline, CR or NUL to "" (a no-op).
    atp=$(jq -j 'if (.agent_transcript_path|type)=="string" and (.agent_transcript_path|test("[\n\r\u0000]")|not) then .agent_transcript_path else "" end' <<<"$payload" 2>/dev/null; printf x)
    atp=${atp%x}
    if [[ $atp == *$'\n'* || $atp == *$'\r'* ]]; then atp=; fi
    hv=$(handback_verdict "$atp")
    [[ $hv == PASS || $hv == FAIL ]] || hv=
  fi
fi
case $sub in
  session-start)
    # Top level only (-maxdepth 1): quarantine markers in quarantine/ are never cleaned up (Gap C).
    # Quarantined states are never cleaned up either (a recreated state would start as explore without reset).
    # Each candidate is re-checked (age and phase) under its own session lock, taken non-blocking (flock -n on fd 7):
    # a busy lock means a writer is active, so the file is skipped. Our own state is already locked on fd 9.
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
    # Gap C: an existing quarantined state is never overwritten; only reset leaves quarantine.
    if [[ -e $state ]] && jq -e -s 'length == 1 and (.[0].phase == "quarantine")' "$state" >/dev/null 2>&1; then exit 0; fi
    fresh_to "$tmp" || deny 'bad session' ;;
  restart)
    # Another writer may have advanced the state since the lockless read. rr=true for the recon fallback restart.
    jq -er -s --argjson r "$rr" '.[0] | if .phase == "done" then .phase="explore" | .explored=false | .planned=false | .executed=false | .strikes=0 | .recon_pending=$r else error("phase changed") end' "$state" >"$tmp" || deny 'restart' ;;
  recon)
    # Main-thread recon fallback allowed in explore or verify: set recon_pending under the lock.
    jq -er -s '.[0] | if .phase == "explore" or .phase == "verify" then .recon_pending=true else error("phase changed") end' "$state" >"$tmp" || deny 'recon' ;;
  planfb)
    # Main-thread plan fallback allowed in plan: set recon_pending under the lock.
    jq -er -s '.[0] | if .phase=="plan" then .recon_pending=true else error("phase changed") end' "$state" >"$tmp" || deny 'plan fallback' ;;
  phase)
    # Maintainer-callable. New label: strikes=0 and back to execute at Grade 1 (plan already exists). Same label: no-op.
    # Quarantine is never exited this way (human reset only). Gap C: refused while the cwd repo's marker exists.
    qkey; [[ ! -e $qfile ]] || deny 'quarantined: phase is refused while the repo marker exists; run reset from inside the repo'
    jq -er -s --arg l "$label" '.[0] | if .phase=="quarantine" then error("quarantined") elif (.plan_phase // "")==$l then .recon_pending=false else .plan_phase=$l | .strikes=0 | .executed=false | .phase="execute" | .recon_pending=false end' "$state" >"$tmp" || deny 'phase (quarantined or bad state)' ;;
  reset)
    # Gap C: the cwd repo's marker is removed FIRST; if that fails, deny before the state is touched (stays quarantined).
    # Lock order everywhere: session lock (fd 9, taken above) THEN repo lock (fd 8) so marker+state sequences are atomic per repo.
    qkey; repo_lock
    rm -f -- "$qfile" || deny 'quarantine marker'
    [[ -e $state ]] || init_state
    jq -e -s "length == 1 and (.[0] | $valid)" "$state" >/dev/null 2>&1 || deny 'bad state'
    jq -er -s '.[0] | .phase="explore" | .explored=false | .planned=false | .executed=false | .strikes=0 | .plan_phase="" | .recon_pending=false' "$state" >"$tmp" || deny 'reset' ;;
  subagent-stop)
    jq -er -s --argjson p "$payload" --arg teacher "$TEACHER_TYPE" --arg hv "$hv" '
      .[0] | if .phase=="explore" and $p.agent_type=="Explore" then .explored=true | .recon_pending=false | .phase="plan"
      elif .phase=="plan" and $p.agent_type=="Plan" then .planned=true | .phase="execute"
      elif .phase=="execute" and ($p.agent_type|IN("general-purpose","claude")) then .executed=true | .phase="verify"
      elif .phase=="verify" and $p.agent_type=="Explore" then .recon_pending=false | .phase="grade"
      # Recon fallback stops advance only while recon_pending is true (set by an allowed fallback call), and clear it.
      elif .phase=="explore" and $p.agent_type=="general-purpose" and .recon_pending==true then .explored=true | .recon_pending=false | .phase="plan"
      elif .phase=="verify" and $p.agent_type=="general-purpose" and .recon_pending==true then .recon_pending=false | .phase="grade"
      elif .phase=="plan" and $p.agent_type=="general-purpose" and .recon_pending==true then .planned=true | .recon_pending=false | .phase="execute"
      elif .phase=="grade" and $p.agent_type==$teacher then
        # Verdict = last non-blank line (blank = empty or whitespace-only); only one trailing CR stripped; exact match.
        # When that line is not a VERDICT line, the validated transcript token ($hv: PASS, FAIL or empty) is used instead.
        ($p.last_assistant_message | if type=="string" then ([split("\n")[] | select(test("^\\s*$")|not)] | last // "" | sub("\r$";"")) else "" end) as $mv |
        (if $mv=="VERDICT: FAIL" or $mv=="VERDICT: PASS" then $mv else (if $hv=="PASS" or $hv=="FAIL" then "VERDICT: "+$hv else "" end) end) as $v |
        # Third consecutive FAIL on this phase quarantines it; PASS clears the strike count.
        if $v=="VERDICT: FAIL" then .executed=false | .strikes+=1 | .phase=(if .strikes >= '"$QUARANTINE_STRIKES"' then "quarantine" else "execute" end)
        elif $v=="VERDICT: PASS" then .phase="done" | .strikes=0
        else . end
      else . end' "$state" >"$tmp" || deny 'transition' ;;
esac
# Grade-phase stop that left the phase at grade: one stderr note naming the case (state is never changed by the note).
if [[ $sub == subagent-stop && $(jq -r '.phase' "$state") == grade && $(jq -r '.phase' "$tmp") == grade ]]; then
  at=$(jq -r '(.agent_type // "") | tostring | @json' <<<"$payload" 2>/dev/null) || at='"?"'
  if [[ $(jq -r '.agent_type // ""' <<<"$payload") != "$TEACHER_TYPE" ]]; then
    echo "router: grade-phase stop ignored, case=agent-type-mismatch: agent_type $at is not exactly \"$TEACHER_TYPE\"; state unchanged" >&2
  elif [[ -z ${atp-} ]]; then
    echo 'router: grade-phase Teacher stop yielded no VERDICT line, case=message-no-verdict (last non-blank line is not exactly VERDICT: PASS|FAIL; no usable transcript path); state unchanged' >&2
  else
    echo 'router: grade-phase Teacher stop yielded no VERDICT line, case=transcript-fallback-empty (no handback verdict in transcript); state unchanged' >&2
  fi
fi
# Gap C: the stop that moves a session from a non-quarantine phase into quarantine writes the cwd repo's marker
# before the quarantined state is saved (fail closed: exit 2, state unchanged). A stop on a quarantined state writes nothing.
if [[ $sub == subagent-stop && $(jq -r '.phase' "$state") != quarantine && $(jq -r '.phase' "$tmp") == quarantine ]]; then
  # Same lock order as reset: session lock (fd 9) then repo lock (fd 8), held until exit across marker write + state save.
  qkey; repo_lock
  qt=$(mktemp "$state_dir/quarantine/.tmp.XXXXXX") || deny 'quarantine marker'
  jq -n --arg s "$sid" --arg r "$qroot" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{session_id:$s,repo_root:$r,timestamp:$t}' >"$qt" && mv -f "$qt" "$qfile" || { rm -f "$qt"; deny 'quarantine marker'; }
fi
mv -f "$tmp" "$state" || deny 'state write'
exit 0
