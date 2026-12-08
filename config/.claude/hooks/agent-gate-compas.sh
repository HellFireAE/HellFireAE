#!/usr/bin/env bash
# PreToolUse (matcher: Agent). Phase-agnostic allowlist: compas.sh enforces phase and the Student model ladder per track.
# Teacher (action) is allowed always in the legacy mode; in compas mode a main-thread action or feelings call needs a TRACK: line
# and a READ-ONLY marker with no --write or --background (compas.sh decides the phase). Explore and feelings are main-thread
# recon only (ADR 0018): denied when the caller is a subagent. Plan is retired (conductor-engine ADR 0025, cited as proposed).
# Subagent Agent/Task calls: logic with model at or below the grade (spec Requirement 10).
# Default (compas) mode: the grade is the strikes of the child's own track entry in $COMPAS_STATE_DIR/<session_id>.json.
# The track is the transcript label of transcript_path (compas.sh transcript-label), and a labelled prompt must name the same
# track and sit in execute. COMPAS_LEGACY exactly 1 selects the legacy behaviour (agent-gate.sh): the grade is the strikes
# in $ROUTER_STATE_DIR/<session_id>.json, read-only; missing = 0. Main-thread decisions are the same in both modes.
child_deny() { echo "agent-gate: ${1:-denied}. Subagent Agent/Task calls are allowed only for logic with model haiku, sonnet or opus, at or below the session grade (strikes 0 = haiku, 1 = sonnet, 2+ = opus)." >&2; exit 2; }
# track_deny LABEL REASON: the ONE builder of every TRACK denial in this gate (spec Requirements 3 and 4). LABEL is the
# resolved transcript or prompt label, or empty (printed as (unresolved)). Every denial names TRACK: <label>, the reason and
# the known labels of the payload session (none when the id is invalid or there is no valid compas state). Re-gate 10.
track_deny() { echo "agent-gate: TRACK: ${1:-(unresolved)}; $2; known labels: $(known_labels_for "${gate_sid:-}")" >&2; exit 2; }
gate_sid=
compas_sh=$(dirname -- "$0")/compas.sh
# JQDEFS: the validator definitions shared with compas.sh (compas-validate.jq beside this gate; re-gate 11). Read in both
# modes; an empty or unreadable file makes every validation below fail, so the gate denies (fail closed).
JQDEFS=$(cat -- "$(dirname -- "$0")/compas-validate.jq" 2>/dev/null)
legacy_mode=0
[[ ${COMPAS_LEGACY:-} == 1 ]] && legacy_mode=1
# cdeny REASON: a child Agent/Task denial decided before the transcript is resolved. Legacy keeps child_deny unchanged;
# compas mode goes through track_deny (TRACK: (unresolved) and the known labels, spec Requirement 4; re-gate 13).
cdeny() { if ((legacy_mode)); then child_deny "$1"; else track_deny '' "$1"; fi; }
child_gate() {
  local t m sid strikes rank want
  [[ $(jq -r '.tool_input|type' <<<"$payload") == object ]] || cdeny "child Agent call needs an object tool_input"
  if ((legacy_mode)); then
    # Legacy (COMPAS_LEGACY=1) reads the three fields exactly as the live agent-gate.sh does (re-gate 8): command substitution
    # strips trailing newlines, so "s1\n" is s1 and "opus\n" is opus. CR and tab are kept, as in the live gate.
    t=$(jq -r 'if (.tool_input.subagent_type|type)=="string" then .tool_input.subagent_type else "" end' <<<"$payload")
    m=$(jq -r 'if (.tool_input.model|type)=="string" then .tool_input.model else "" end' <<<"$payload")
    sid=$(jq -r 'if (.session_id|type)=="string" then .session_id else "" end' <<<"$payload")
  else
    jget t 'if (.tool_input.subagent_type|type)=="string" then .tool_input.subagent_type else "" end'
    jget m 'if (.tool_input.model|type)=="string" then .tool_input.model else "" end'
    jget sid 'if (.session_id|type)=="string" then .session_id else "" end'
  fi
  case $t in
    logic) ;;
    *) cdeny "subagent type not allowed" ;;
  esac
  case $m in haiku) want=0 ;; sonnet) want=1 ;; opus) want=2 ;; *) cdeny "subagent model must be haiku, sonnet or opus" ;; esac
  if ((legacy_mode)); then
    strikes=0
    if [[ $sid =~ ^[A-Za-z0-9_-]{1,128}$ && -f $router_dir/$sid.json ]]; then
      strikes=$(jq -er -s 'if length == 1 and (.[0]|type) == "object" and (.[0].strikes|type) == "number" and .[0].strikes >= 0 and (.[0].strikes|floor) == .[0].strikes then (if .[0].strikes > 2 then 2 else .[0].strikes end) else error("state") end' "$router_dir/$sid.json" 2>/dev/null) || child_deny "session state unreadable"
    fi
    rank=$((strikes > 2 ? 2 : strikes))
  else
    compas_rank "$sid"; rank=$grade_out
  fi
  if ((legacy_mode)); then
    ((want <= rank)) || child_deny "subagent model above the session grade"
  else
    # The same message and TRACK builder as compas.sh child_dispatch (re-gate 12); grade_L is the child's own label.
    ((want <= rank)) || track_deny "$grade_L" 'subagent model is above the grade of this track (strikes 0 = haiku, 1 = sonnet, 2+ = opus)'
  fi
  return 0
}
# compas_rank SID: sets grade_out to the grade (strikes capped at 2) of the child's own track entry, or denies (exit 2,
# called without a subshell so the exit applies). Writes nothing.
compas_rank() {
  local sid=$1 tp L lab f row phase strikes re
  [[ $sid =~ ^[A-Za-z0-9_-]{1,128}$ ]] || track_deny '' "invalid session id; no compas state can be read"
  # A NUL in transcript_path is refused before extraction: command substitution would silently drop it and read a path
  # without it (compas.sh transcript-label --payload refuses the same payload).
  # Defence in depth, unreachable from a hook call: the top-level escaped-NUL scan above already refuses a NUL in any string of
  # the payload (only agent_transcript_path and last_assistant_message are exempt, never transcript_path), so this denial is
  # never the first to fire. Kept so the extraction below stays safe if that scan is ever narrowed. Proof: gate tabc row
  # 'escaped NUL in transcript_path' is denied by the scan with the same TRACK line; no payload reaches this check with a NUL.
  jq -e 'if (.transcript_path | type) == "string" then (.transcript_path | contains("\u0000") | not) else true end' <<<"$payload" >/dev/null 2>&1 \
    || track_deny '' 'child call has no resolvable transcript label (transcript_path contains NUL)'
  # jq -j with a sentinel: a trailing newline in the path must survive command substitution so the reader rejects it.
  tp=$(jq -j 'if (.transcript_path|type)=="string" then .transcript_path + "x" else "" end' <<<"$payload")
  tp=${tp%x}
  L=$(bash "$compas_sh" transcript-label "$tp" 2>/dev/null)
  [[ -n $L ]] || track_deny '' 'child call has no resolvable transcript label (transcript_path absent, unreadable, outside the root, or without a TRACK marker)'
  # Ordered child path, the same order as compas.sh child_dispatch (re-gate 11): the state is read only now, after the
  # transcript label resolved, so every state denial names TRACK: $L and the known labels (re-gate 10). The WHOLE state must
  # pass the shared validator (state_ok) before any label or entry check. Then the unknown label, the malformed marker, and
  # the prompt-label mismatch, so an unknown label with a different prompt label is denied by the same rule as the matching one.
  f=$COMPAS_STATE_DIR/$sid.json
  [[ -e $f ]] || track_deny "$L" "no compas state for session $sid"
  jq -e -s "$JQDEFS length == 1 and (.[0] | state_ok)" "$f" >/dev/null 2>&1 || track_deny "$L" "bad compas state for session $sid"
  [[ $(jq -r --arg l "$L" '.tracks | has($l)' "$f") == true ]] || track_deny "$L" 'unknown label'
  lab=$(jq -r '(.tool_input.prompt | if type == "string" then split("\n") | map(select(test("^\\s*$") | not)) | (.[0] // "") | sub("\r$"; "") else "" end)' <<<"$payload")
  if [[ $lab == TRACK:* ]]; then
    re='^TRACK: [A-Za-z0-9._:-]{1,64}$'
    [[ $lab =~ $re && ${lab#TRACK: } != . && ${lab#TRACK: } != .. ]] || track_deny "$L" 'the child TRACK marker is not an exact valid label line'
  fi
  if [[ $lab == TRACK:* && $lab != "TRACK: $L" ]]; then track_deny "$L" 'child prompt label does not match its transcript label'; fi
  row=$(jq -er --arg l "$L" '.tracks[$l] | if (.phase | type) == "string" and (.strikes | type) == "number" and .strikes >= 0 and (.strikes | floor) == .strikes
    then "\(.phase) \(if .strikes > 2 then 2 else .strikes end)" else error("entry") end' "$f" 2>/dev/null) || track_deny "$L" 'bad compas entry'
  phase=${row% *}; strikes=${row#* }
  if [[ $lab == TRACK:* && $phase != execute ]]; then track_deny "$L" "child call is refused: its entry is in phase $phase, not execute"; fi
  grade_out=$strikes
  grade_L=$L
}
deny() { echo "agent-gate: ${1:-denied}. Allowed: main thread Agent(Explore, haiku) and Agent(feelings) for recon; Agent(action) as read-only Teacher; Agent(logic) with model haiku, sonnet or opus as Student. Subagents may not call Explore, feelings or Plan." >&2; exit 2; }
# Plan retirement text (P1): the same denial in the legacy and the compas gate. Compas mode names TRACK and the known labels.
RETIRED_MSG='Agent(Plan) is retired (conductor-engine ADR 0025). Recon is Agent(Explore, haiku) or Agent(feelings) with TRACK and READ-ONLY; the Teacher (action) writes the plan in phase plan.'
retired_deny() {
  local ml= re='^TRACK: ([A-Za-z0-9._:-]{1,64})$'
  if ((legacy_mode)); then echo "agent-gate: $RETIRED_MSG" >&2; exit 2; fi
  if [[ $lab0 =~ $re && ${BASH_REMATCH[1]} != . && ${BASH_REMATCH[1]} != .. ]]; then ml=${BASH_REMATCH[1]}; fi
  track_deny "$ml" "$RETIRED_MSG"
}
# main_ro_gate WHAT: compas mode only, for a main-thread feelings or Teacher (action) call. The same rule compas.sh applies in
# main_dispatch: the first prompt line is TRACK: <label>, the prompt has READ-ONLY, and it has no --write and no --background.
main_ro_gate() {
  local pr ml= re='^TRACK: ([A-Za-z0-9._:-]{1,64})$'
  jget pr 'if (.tool_input.prompt | type) == "string" then .tool_input.prompt else "" end' || pr=
  [[ $lab0 == TRACK:* ]] || track_deny '' 'the first non-blank line of the prompt must be TRACK: <label> (no marker found)'
  if [[ $lab0 =~ $re ]]; then ml=${BASH_REMATCH[1]}; fi
  [[ $pr == *READ-ONLY* && $pr != *--write* && $pr != *--background* ]] || track_deny "$ml" "$1 needs a READ-ONLY marker and no --write or --background"
  return 0
}
command -v jq >/dev/null || deny "jq missing"
router_dir=${ROUTER_STATE_DIR:-$HOME/.claude/state/router}
COMPAS_STATE_DIR=${COMPAS_STATE_DIR:-$HOME/.claude/state/compas}
# jget VAR FILTER: sets VAR to the string FILTER yields from the payload, every character kept (re-gate 7; same rule as
# compas.sh). The sentinel is removed inside the function, so no caller's $(...) strips a trailing newline, CR, tab or space.
jget() { local v; v=$(jq -j "($2) + \"x\"" <<<"$payload" 2>/dev/null) || return 1; printf -v "$1" '%s' "${v%x}"; }
# known_labels_for SID: the known labels of SID's compas state, or "none" when the id is invalid, the state file is absent or
# it is not a valid state object. Writes nothing; the labels are named only in denial messages (spec Requirement 4).
known_labels_for() {
  local k=none
  if [[ $1 =~ ^[A-Za-z0-9_-]{1,128}$ && -f $COMPAS_STATE_DIR/$1.json ]]; then
    k=$(jq -r -s "$JQDEFS if length == 1 and (.[0] | state_ok) then (.[0].tracks | keys_unsorted | if length == 0 then \"none\" else join(\" \") end) else \"none\" end" "$COMPAS_STATE_DIR/$1.json" 2>/dev/null) || k=none
  fi
  printf '%s' "$k"
}
# nul_deny MESSAGE TEXT: a NUL refusal through track_deny, so it also names the TRACK: marker and the known labels (spec
# Requirement 4). TEXT is the payload, or its bytes with the NULs removed; the session id is read from TEXT only when it is a
# string without NUL (re-gate 12). The labels come from that id only when it is valid and its state file exists.
nul_deny() {
  gate_sid=$(jq -j 'if (.session_id | type) == "string" and (.session_id | contains("\u0000") | not) then .session_id + "x" else "" end' <<<"$2" 2>/dev/null)
  gate_sid=${gate_sid%x}
  track_deny '' "$1"
}
# Same stdin rule as compas.sh (re-gate 6, parity): raw NUL bytes are counted in a file and refused before the bytes reach a
# variable (bash drops a NUL inside command substitution, silently changing the payload). A decoded NUL (JSON \u0000) in any
# string or object key is refused before any field is extracted below. The two subagent-stop text fields are exempt there
# because the gate never reads them; compas.sh applies the identical filter.
rawin=$(mktemp "${TMPDIR:-/tmp}/agent-gate.XXXXXX") || deny "bad payload: temporary file"
trap 'rm -f -- "$rawin"' EXIT
cat >"$rawin" 2>/dev/null || deny "bad payload: cannot read payload"
[[ $(tr -dc '\000' <"$rawin" | wc -c) -eq 0 ]] || nul_deny "bad payload: stdin contains a NUL byte; stdin must be exactly one JSON object" "$(tr '\000' ' ' <"$rawin")"
payload=$(cat "$rawin") || deny "bad payload"
# The payload session id, for the labels that every TRACK denial names (track_deny). Empty when it is absent or not a string.
jget gate_sid 'if (.session_id | type) == "string" then .session_id else "" end' 2>/dev/null || gate_sid=
if [[ -n ${payload//[[:space:]]/} ]]; then
  # Malformed input is its own cause (re-gate 13): not one JSON object means no session can be inferred, so the note says
  # only that, with no TRACK: and no labels, and never claims a NUL.
  jq -e -s 'length == 1 and (.[0] | type == "object")' <<<"$payload" >/dev/null 2>&1 || deny "bad payload: stdin must be exactly one JSON object"
  jq -e 'del(.agent_transcript_path, .last_assistant_message) | [.. | (strings, (objects | keys[]))] | any(contains("\u0000")) | not' \
    <<<"$payload" >/dev/null 2>&1 \
    || nul_deny "bad payload: a string in stdin contains a NUL character (escaped NUL); stdin must be exactly one JSON object without NUL" "$payload"
fi
if ((!legacy_mode)) && [[ -n ${payload//[[:space:]]/} ]]; then
  # Field rules shared with compas.sh (re-gate 7). Values are read exactly (jget), so a trailing newline, CR, tab or space
  # is seen here and rejected, not stripped.
  if [[ $(jq -r '.session_id | type' <<<"$payload" 2>/dev/null) == string ]]; then
    jget sidv '.session_id'
    [[ $sidv =~ ^[A-Za-z0-9_-]{1,128}$ ]] || track_deny '' "invalid session id; no compas state can be read"
  fi
  jget tn 'if (.tool_name | type) == "string" then .tool_name else "" end'
  [[ -z $tn || $tn =~ ^[A-Za-z0-9_:.-]+$ ]] || deny "bad payload: tool_name must be a plain tool name"
  jget lab0 'if (.tool_input.prompt | type) == "string" then (.tool_input.prompt | split("\n") | map(select(test("^\\s*$") | not)) | (.[0] // "") | sub("\r$"; "")) else "" end'
  # Main-thread payloads only (re-gate 11): a child's malformed marker is judged on the ordered child path (child_gate ->
  # compas_rank), after its transcript label and state. The marker rule matches compas.sh: "." and ".." are not labels.
  jget cid 'if (.agent_id | type) == "string" then .agent_id else "" end' || cid=
  # A main-thread Agent call with no object tool_input has no prompt and so no marker (Req 3): TRACK: and the labels.
  if [[ -z $cid && $(jq -r '.tool_input | type' <<<"$payload" 2>/dev/null) != object ]]; then track_deny '' 'Agent call needs an object tool_input'; fi
  if [[ $lab0 == TRACK:* && -z $cid ]]; then
    re='^TRACK: [A-Za-z0-9._:-]{1,64}$'
    [[ $lab0 =~ $re && ${lab0#TRACK: } != . && ${lab0#TRACK: } != .. ]] || track_deny '' 'the TRACK marker must be exactly TRACK: <label>'
  fi
fi
choice=$(jq -er -s '
  if length != 1 or (.[0] | type) != "object" then error("bad payload")
  elif (.[0].agent_id | type) == "string" and (.[0].agent_id | length) > 0 then
    (if (.[0].tool_input | type) == "object" and (.[0].tool_input.subagent_type | IN("Explore","Plan","feelings")) then "child_recon" else "child" end)
  elif (.[0].tool_input | type) != "object" then error("bad tool_input")
  else .[0].tool_input as $input |
    if $input.subagent_type == "Explore" then "always"
    elif $input.subagent_type == "feelings" then "feelings"
    elif $input.subagent_type == "Plan" then "retired"
    elif $input.subagent_type == "action" then "teacher"
    elif ($input.subagent_type == "logic") and ($input.model | IN("haiku","sonnet","opus")) then "always"
    else "deny" end
  end' <<<"$payload" 2>/dev/null) || { ((legacy_mode)) && deny "bad payload"; track_deny '' "bad payload: the Agent call could not be classified"; }
case $choice in
  always) exit 0 ;;
  feelings) ((legacy_mode)) || main_ro_gate feelings; exit 0 ;;
  teacher) ((legacy_mode)) || main_ro_gate action; exit 0 ;;
  retired) retired_deny ;;
  child) child_gate; exit 0 ;;
  child_recon) if ((legacy_mode)); then deny "subagent may not call Explore, feelings or Plan"; else track_deny '' "subagent may not call Explore, feelings or Plan"; fi ;;
  *) deny "agent type or model not allowed" ;;
esac
