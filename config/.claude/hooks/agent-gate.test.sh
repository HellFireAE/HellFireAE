#!/usr/bin/env bash
# Table test for the agent gate. Usage: agent-gate.test.sh [--legacy-only] [path-to-gate]
# Default gate: agent-gate-compas.sh. The legacy group (every case below, run with COMPAS_LEGACY=1) runs for either gate;
# --legacy-only runs only that group, e.g. against the live agent-gate.sh.
LEGACY_ONLY=0
if [[ ${1:-} == --legacy-only ]]; then LEGACY_ONLY=1; shift; fi
G=${1:-$(dirname "$0")/agent-gate-compas.sh}
T=$(mktemp -d "${TMPDIR:-/tmp}/agent-gate.XXXXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/installed/openai-codex/codex" "$T/absent" "$T/override" "$T/state"
# Session state for child Agent calls (Gap A reads strikes); isolated from the real state dir.
export ROUTER_STATE_DIR=$T/state
export COMPAS_STATE_DIR=$T/cstate ROUTER_TRANSCRIPT_ROOT=$T/projects
# Legacy group: the compas gate must behave exactly as the live agent-gate.sh under COMPAS_LEGACY=1.
export COMPAS_LEGACY=1
unset CODEX_PLUGIN_DIR
n=0; f=0
chk() { # expect root type model [prompt] [hint]
  local exp=$1 root=$2 type=$3 model=$4 prompt=${5:-} hint=${6:-} payload rc err
  payload=$(jq -nc --arg t "$type" --arg m "$model" --arg p "$prompt" \
    '{tool_input:{subagent_type:$t,model:$m,prompt:$p}}')
  err=$(AGENT_GATE_PLUGIN_ROOT="$T/$root" bash "$G" <<<"$payload" 2>&1); rc=$?
  n=$((n+1))
  if { [[ $exp == allow && $rc -ne 0 ]] || [[ $exp == deny && $rc -ne 2 ]] || [[ -n $hint && $err != *"$hint"* ]]; }; then
    f=$((f+1)); echo "FAIL want=$exp root=$root type=$type model=$model rc=$rc: $err"
  fi
}
chk allow installed Explore ""; chk allow absent Explore ""
chk allow installed Plan ""; chk allow absent Plan ""
chk deny installed Explore2 ""; chk deny absent Explore2 ""
chk deny installed Planner ""; chk deny absent Planner ""
chk deny installed explore ""; chk deny absent explore ""
chk allow installed codex:codex-rescue ""; chk deny absent codex:codex-rescue "" "" sonnet
chk deny installed codex: ""; chk deny installed codex:../x ""; chk deny installed codex:other ""
# Deny message names the real allowed set (main-thread recon, Teacher, Student ladder).
chk deny absent Planner "" "" "Agent(Plan, opus)"; chk allow installed Plan "" "" ; chk deny absent Explore2 "" "" "Agent(Explore, haiku)"
chk deny absent Explore2 "" "" "Agent(general-purpose|claude)"
# Main-thread recon fallback (Gap B): general-purpose haiku with READ-ONLY passes the gate; the router enforces phase.
# Without READ-ONLY the gate still allows it (it is a Student-shaped general-purpose haiku call); the router denies it outside explore, verify and done.
chk allow absent general-purpose haiku "READ-ONLY recon: list the hook files"; chk allow installed general-purpose haiku "READ-ONLY recon"
chk allow absent general-purpose haiku "review the hooks"
chk deny absent Explore2 "" "" "general-purpose, haiku) with READ-ONLY in the prompt as recon fallback"
# Students: general-purpose or claude on the haiku/sonnet/opus ladder, any root state.
for root in installed absent missing; do
  for model in haiku sonnet opus; do
    chk allow "$root" general-purpose "$model"; chk allow "$root" claude "$model"
  done
done
# Students: anything else is denied.
for model in '' $'sonnet\n' 'unknown sonnet' 'opus4' 'Sonnet'; do
  chk deny installed general-purpose "$model"; chk deny absent claude "$model"
done
chk deny installed general-purpose ""; chk deny absent general-purpose ""
chk deny installed claude ""; chk deny absent claude ""
chk deny installed "" ""; chk deny absent "" ""
chk deny absent general-purpose "" '"subagent_type":"Explore"'
chk deny absent unknown sonnet; chk deny installed codex2:foo sonnet
chk deny absent $'Explore\n' ""; chk deny absent claude $'sonnet\n'
# Missing type, malformed payload, and explicit plugin override.
for payload in '{"tool_input":{}}' '{' '{"tool_input":"x"}' '{"tool_input":[]}' '{"tool_input":null}' '{"tool_input":{"subagent_type":[]}}' '{"tool_input":{"subagent_type":null}}' ; do
  err=$(AGENT_GATE_PLUGIN_ROOT="$T/absent" bash "$G" <<<"$payload" 2>&1); rc=$?
  n=$((n+1)); [[ $rc -eq 2 ]] || { f=$((f+1)); echo "FAIL malformed/missing type rc=$rc: $err"; }
done
for dir in "$T/override" "$T/missing"; do
  rc=0; CODEX_PLUGIN_DIR="$dir" AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<'{"tool_input":{"subagent_type":"codex:codex-rescue"}}' >/dev/null 2>&1 || rc=$?
  want=2; [[ -d $dir ]] && want=0
  n=$((n+1)); [[ $rc -eq $want ]] || { f=$((f+1)); echo "FAIL override=$dir rc=$rc want=$want"; }
done
# Gap A tightens this case (Phase 2): no session state means grade haiku, so child general-purpose/opus is denied. Was rc 0 before Gap A.
for payload in '{"agent_id":"nested","tool_input":{"subagent_type":"general-purpose","model":"opus"}}'; do
  rc=0; AGENT_GATE_PLUGIN_ROOT="$T/missing" bash "$G" <<<"$payload" >/dev/null 2>&1 || rc=$?
  n=$((n+1)); [[ $rc -eq 2 ]] || { f=$((f+1)); echo "FAIL nested agent rc=$rc (want 2: no state = haiku grade)"; }
done
# Subagents (agent_id set) may not call Explore or Plan; other child calls keep the existing allowance.
for t in Explore Plan; do
  rc=0; err=$(AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$(jq -nc --arg t "$t" '{agent_id:"child",tool_input:{subagent_type:$t,model:"haiku"}}')" 2>&1) || rc=$?
  n=$((n+1)); [[ $rc -eq 2 && $err == *"may not call Explore or Plan"* ]] || { f=$((f+1)); echo "FAIL child $t rc=$rc: $err"; }
done
# Gap A: child general-purpose/sonnet is allowed only at grade sonnet, so seed this session's strikes at 1.
printf '{"strikes":1,"session_id":"child-s1"}\n' > "$T/state/child-s1.json"
rc=0; AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<'{"agent_id":"child","session_id":"child-s1","tool_input":{"subagent_type":"general-purpose","model":"sonnet"}}' >/dev/null 2>&1 || rc=$?
n=$((n+1)); [[ $rc -eq 0 ]] || { f=$((f+1)); echo "FAIL child general-purpose rc=$rc"; }
rc=0; CODEX_PLUGIN_DIR= AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<'{"tool_input":{"subagent_type":"codex:codex-rescue"}}' >/dev/null 2>&1 || rc=$?
n=$((n+1)); [[ $rc -eq 0 ]] || { f=$((f+1)); echo "FAIL empty CODEX_PLUGIN_DIR rc=$rc"; }
# Empty root must match the default root's behavior.
payload='{"tool_input":{"subagent_type":"codex:codex-rescue"}}'
rc_empty=0; AGENT_GATE_PLUGIN_ROOT= bash "$G" <<<"$payload" >/dev/null 2>&1 || rc_empty=$?
rc_default=0; env -u AGENT_GATE_PLUGIN_ROOT bash "$G" <<<"$payload" >/dev/null 2>&1 || rc_default=$?
n=$((n+1)); [[ $rc_empty -eq $rc_default ]] || { f=$((f+1)); echo "FAIL empty root rc=$rc_empty default=$rc_default"; }
err=$(PATH="$T/absent" /bin/bash "$G" <<<'{}' 2>&1); rc=$?
n=$((n+1)); [[ $rc -eq 2 && $err == *"jq missing"* ]] || { f=$((f+1)); echo "FAIL missing jq rc=$rc: $err"; }
# Gap A (child callers, Phase 2): general-purpose|claude at or below the session grade (strikes 0 haiku, 1 sonnet, 2+ opus).
# Same case table as router.test.sh child Agent calls. Child decisions write no state.
for s in 0 1 2 3; do printf '{"strikes":%s,"session_id":"g%s"}\n' "$s" "$s" > "$T/state/g$s.json"; done
printf '{"strikes":"1"}\n' > "$T/state/gstr.json"; printf '{' > "$T/state/gbad.json"
cchk() { # want(allow|deny) sid type model|<none> [prompt]
  local exp=$1 sid=$2 type=$3 model=$4 prompt=${5-} payload rc err
  payload=$(jq -nc --arg tn "${CTOOL:-}" --arg s "$sid" --arg t "$type" --arg m "$model" --arg p "$prompt" '
    {agent_id:"child", tool_input:({subagent_type:$t} + (if $m=="<none>" then {} else {model:$m} end) + (if $p=="" then {} else {prompt:$p} end))}
    + (if $s=="" then {} else {session_id:$s} end) + (if $tn=="" then {} else {tool_name:$tn} end)')
  err=$(AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" 2>&1); rc=$?
  n=$((n+1))
  if { [[ $exp == allow && $rc -ne 0 ]] || [[ $exp == deny && $rc -ne 2 ]]; }; then
    f=$((f+1)); echo "FAIL child want=$exp sid=$sid type=$type model=$model rc=$rc: $err"
  fi
}
for s in 0 1 2 3; do
  for type in Explore Plan codex:codex-rescue general-purpose claude wrong; do
    for model in haiku sonnet opus unknown; do
      exp=deny
      if [[ $type == general-purpose || $type == claude ]]; then
        case $model in haiku) r=0 ;; sonnet) r=1 ;; opus) r=2 ;; *) r=9 ;; esac
        g=$((s > 2 ? 2 : s))
        ((r <= g)) && exp=allow
      fi
      cchk "$exp" "g$s" "$type" "$model"
    done
  done
done
cchk deny g0 general-purpose '<none>'; cchk deny g3 general-purpose ''; cchk deny g3 claude '<none>'
cchk allow '' general-purpose haiku; cchk deny '' general-purpose sonnet
cchk deny '../x' general-purpose sonnet; cchk allow '../x' general-purpose haiku
cchk deny gbad general-purpose haiku; cchk deny gstr general-purpose haiku
cchk allow g0 general-purpose haiku 'READ-ONLY recon'; cchk deny g0 general-purpose sonnet 'READ-ONLY recon'
cchk deny g3 codex:codex-rescue haiku 'READ-ONLY review --wait'
cchk allow newchild general-purpose haiku; n=$((n+1)); [[ ! -e $T/state/newchild.json ]] || { f=$((f+1)); echo "FAIL child call created state"; }
err=$(AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<'{"agent_id":"child","session_id":"g0","tool_input":{"subagent_type":"general-purpose","model":"sonnet"}}' 2>&1 >/dev/null); rc=$?
n=$((n+1)); [[ $rc -eq 2 && $err == *"at or below the session grade"* ]] || { f=$((f+1)); echo "FAIL child deny message rc=$rc: $err"; }
# Overflow-safe grade: huge or scientific-notation integer strikes clamp to opus (2); fractional/negative stay denied.
printf '{"strikes":1e100}\n' > "$T/state/gbig1.json"; printf '{"strikes":99999999999999999999999999}\n' > "$T/state/gbig2.json"
printf '{"strikes":2}\n' > "$T/state/gsm2.json"; printf '{"strikes":1.5}\n' > "$T/state/gfrac.json"; printf '{"strikes":-1}\n' > "$T/state/gneg.json"
for sid in gbig1 gbig2 gsm2; do cchk allow $sid general-purpose opus; cchk allow $sid claude sonnet; cchk allow $sid general-purpose haiku; cchk deny $sid Plan haiku; done
cchk deny gfrac general-purpose haiku; cchk deny gneg general-purpose haiku
# Legacy parity with the live gate (re-gate 8): agent-gate.sh reads each child field by command substitution, which strips
# trailing newlines but keeps CR and tab. Legacy mode must reach the live decision on the same raw child payload, so s1 at
# strikes 2 allows opus for "s1\n" (live allows) and denies it for "s1\r" and "s1\t" (live denies). lpar runs both gates
# and fails unless both give the spec decision (with --legacy-only, G is the live gate and LIVE is the same file).
LIVE=$(dirname "$0")/agent-gate.sh
printf '{"strikes":2,"session_id":"s1"}\n' > "$T/state/s1.json"
lpar() { # WANT SID TYPE MODEL: both gates give WANT (allow|deny) for the raw child payload.
  local exp=$1 payload rl=0 rv=0 want=2
  [[ $exp == allow ]] && want=0
  payload=$(jq -nc --arg s "$2" --arg t "$3" --arg m "$4" '{agent_id:"child", session_id:$s, tool_input:{subagent_type:$t, model:$m}}')
  AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" >/dev/null 2>&1 || rl=$?
  AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$LIVE" <<<"$payload" >/dev/null 2>&1 || rv=$?
  n=$((n+1))
  if [[ $rl -ne $want || $rv -ne $want ]]; then f=$((f+1)); echo "FAIL parity want=$exp sid=[$2] type=[$3] model=[$4]: gate rc=$rl live rc=$rv"; fi
}
lpar allow $'s1\n' general-purpose opus; lpar deny $'s1\r' general-purpose opus; lpar deny $'s1\t' general-purpose opus
lpar allow $'s1\n' general-purpose sonnet; lpar allow s1 general-purpose opus
lpar allow s1 $'general-purpose\n' haiku; lpar deny s1 $'general-purpose\t' haiku
lpar allow s1 general-purpose $'opus\n'; lpar deny s1 general-purpose $'opus\t'
# ../x is an invalid id: no state is read, so it is grade 0 (haiku only) in both gates.
lpar allow '../x' general-purpose haiku; lpar deny '../x' general-purpose opus
# Same child matrix for the Task tool name.
for CTOOL in Task Agent; do
  for s in 0 1 2 3; do
    for type in Explore Plan codex:codex-rescue general-purpose claude wrong; do
      for model in haiku sonnet opus unknown; do
        exp=deny
        if [[ $type == general-purpose || $type == claude ]]; then
          case $model in haiku) r=0 ;; sonnet) r=1 ;; opus) r=2 ;; *) r=9 ;; esac
          g=$((s > 2 ? 2 : s)); ((r <= g)) && exp=allow
        fi
        cchk "$exp" "g$s" "$type" "$model"
      done
    done
  done
  cchk deny g3 general-purpose '<none>'; cchk allow '' general-purpose haiku; cchk deny '' general-purpose sonnet; cchk deny gbad general-purpose haiku
  cchk allow gbig1 general-purpose opus
done
CTOOL=
if [[ $LEGACY_ONLY == 0 ]]; then
# ---- Compas group (default, COMPAS_LEGACY unset): a child's grade comes from the per-track entry named by the
# transcript label of transcript_path (spec Definitions Transcript label, Requirements 4, 6 and 10; accepted residuals R1, R2).
unset COMPAS_LEGACY
must() { n=$((n+1)); "$@" >/dev/null 2>&1 || { f=$((f+1)); echo "FAIL $*"; }; }
mkdir -p "$T/projects" "$T/outside" "$COMPAS_STATE_DIR"
# tr NAME TEXT: transcript $T/projects/NAME.jsonl whose only record is a user message with TEXT.
trf() { jq -nc --arg x "$2" '{type:"user", message:{role:"user", content:$x}}' >"$T/projects/$1.jsonl"; }
trf a $'TRACK: t:a\ndo work'; trf b $'TRACK: t:b\ndo work'; trf c $'TRACK: t:c\ndo work'; trf v $'TRACK: t:v\ndo work'
trf crlf $'TRACK: t:a\r\ndo work'; trf none 'no marker here'; trf late $'intro\nTRACK: t:a'; trf bad 'TRACK: a/b'; trf zz 'TRACK: t:zz'
jq -nc '{type:"assistant", message:{role:"assistant", content:"TRACK: t:a"}}' >"$T/projects/nouser.jsonl"
jq -nc '{type:"user", message:{role:"user", content:"TRACK: t:a"}}' >"$T/outside/a.jsonl"
ln -sf "$T/outside/a.jsonl" "$T/projects/link.jsonl"
A=$T/projects/a.jsonl; B=$T/projects/b.jsonl; C=$T/projects/c.jsonl; V=$T/projects/v.jsonl
# cst SID TRACKS_JSON: a valid compas state for SID; entries get the default flags and last_fail null.
cst() { jq -nc --arg s "$1" --argjson t "$2" '{session_id:$s, repo_tier:"unknown", tracks:($t | with_entries(.value |= ({explored:false, planned:false, executed:false, recon_pending:false, plan_pending:false, last_fail:null} + .)))}' >"$COMPAS_STATE_DIR/$1.json"; }
cst cs1 '{"t:a":{"phase":"execute","strikes":0},"t:b":{"phase":"execute","strikes":2},"t:c":{"phase":"explore","strikes":0},"t:v":{"phase":"verify","strikes":0}}'
cst cs2 '{"t:b":{"phase":"execute","strikes":2}}'
cst cs3 '{"t:a":{"phase":"execute","strikes":0}}'
cst ms '{"t:a":{"phase":"execute","strikes":2}}'
printf '{' >"$COMPAS_STATE_DIR/cs5.json"
# Legacy router state for the same sessions: the compas gate must never read it (cs4 has no compas state at all).
printf '{"strikes":0,"session_id":"cs2"}\n' >"$T/state/cs2.json"
printf '{"strikes":2,"session_id":"cs3"}\n' >"$T/state/cs3.json"
printf '{"strikes":2,"session_id":"cs4"}\n' >"$T/state/cs4.json"
printf '{"strikes":0,"session_id":"ms"}\n' >"$T/state/ms.json"
cp "$COMPAS_STATE_DIR/cs1.json" "$T/scratch-cs1.before"
# kchk WANT SID TRANSCRIPT|<none>|<num> TYPE MODEL [PROMPT] [HINT]: a child call (agent_id set) under the compas gate.
kchk() {
  local exp=$1 sid=$2 tp=$3 type=$4 model=$5 prompt=${6-} hint=${7-} payload rc err
  payload=$(jq -nc --arg s "$sid" --arg tp "$tp" --arg t "$type" --arg m "$model" --arg p "$prompt" '
    {agent_id:"child", session_id:$s, tool_input:({subagent_type:$t, model:$m} + (if $p == "" then {} else {prompt:$p} end))}
    + (if $tp == "<none>" then {} elif $tp == "<num>" then {transcript_path:42} else {transcript_path:$tp} end)')
  err=$(AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" 2>&1); rc=$?
  n=$((n+1))
  if { [[ $exp == allow && $rc -ne 0 ]] || [[ $exp == deny && $rc -ne 2 ]] || [[ -n $hint && $err != *"$hint"* ]]; }; then
    f=$((f+1)); echo "FAIL compas child want=$exp sid=$sid tp=$tp type=$type model=$model rc=$rc: $err"
  fi
}
# Grade follows the entry's strikes: t:a = 0 (haiku only), t:b = 2 (opus); an unlabelled child is not checked against phase.
kchk allow cs1 "$A" general-purpose haiku; kchk deny cs1 "$A" general-purpose sonnet; kchk deny cs1 "$A" general-purpose opus
kchk allow cs1 "$A" claude haiku; kchk deny cs1 "$A" claude sonnet
for m in haiku sonnet opus; do kchk allow cs1 "$B" general-purpose $m; kchk allow cs1 "$B" claude $m; done
kchk allow cs1 "$C" general-purpose haiku; kchk deny cs1 "$C" general-purpose sonnet
kchk allow cs1 "$T/projects/crlf.jsonl" general-purpose haiku
kchk allow cs2 "$B" general-purpose opus; kchk deny cs3 "$A" general-purpose sonnet
kchk allow cs1 "$B" general-purpose opus; kchk deny cs1 "$A" general-purpose opus
# Types and models: Explore, Plan, codex and unknown types are denied; models outside haiku/sonnet/opus are denied.
for t in Explore Plan codex:codex-rescue wrong; do kchk deny cs1 "$A" "$t" haiku; done
for m in unknown '' Sonnet; do kchk deny cs1 "$B" general-purpose "$m"; done
# Unresolved, unknown and rejected transcript labels, and absent or rejected transcript_path, all deny with the TRACK: message.
kchk deny cs1 '<none>' general-purpose haiku '' 'TRACK:'
kchk deny cs1 '<num>' general-purpose haiku '' 'TRACK:'
kchk deny cs1 projects/a.jsonl general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/../projects/a.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/outside/a.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/link.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$A"$'\n' general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/missing.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/none.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/late.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/nouser.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/bad.jsonl" general-purpose haiku '' 'TRACK:'
kchk deny cs1 "$T/projects/zz.jsonl" general-purpose haiku '' 't:b'
# No compas entry for the session (cs4 has a legacy file only) or a corrupt compas state: denied (fail closed).
kchk deny cs4 "$A" general-purpose haiku '' 'TRACK:'
kchk deny cs5 "$A" general-purpose haiku
# Residual R1 mitigations: a TRACK: label differing from the transcript label, an entry not in execute, and a labelled
# call above its own entry's grade are denied; a matching labelled call in execute is allowed.
kchk deny cs1 "$A" general-purpose haiku $'TRACK: t:b\ndo work'
kchk allow cs1 "$A" general-purpose haiku $'TRACK: t:a\ndo work'
kchk deny cs1 "$A" general-purpose sonnet $'TRACK: t:a\ndo work'
kchk deny cs1 "$C" general-purpose haiku $'TRACK: t:c\ndo work'
kchk deny cs1 "$V" general-purpose haiku $'TRACK: t:v\ndo work'
kchk allow cs1 "$B" general-purpose sonnet $'TRACK: t:b\ndo work'
# Child Explore or Plan is denied (ADR 0018), as in the legacy group.
kchk deny cs1 "$A" Explore haiku; kchk deny cs1 "$A" Plan haiku
# Main-thread decisions are unchanged in compas mode (no state read): the same probes as the legacy group.
chk allow installed Explore ""; chk allow installed Plan ""; chk deny absent Explore2 ""; chk deny installed general-purpose ""
chk allow installed general-purpose opus ""; chk allow absent general-purpose haiku "READ-ONLY recon"
chk deny absent Explore2 "" "" "Agent(Explore, haiku)"
# Mode selection (spec Definitions, Operating mode): ms has compas strikes 2 (opus allowed) and legacy strikes 0 (haiku only).
# Only COMPAS_LEGACY exactly 1 selects legacy; unset, empty and every other value select compas.
ms() { # WANT VALUE|unset: an opus child call on ms with transcript a.jsonl.
  local exp=$1 val=$2 rc=0 payload
  payload=$(jq -nc --arg tp "$A" '{agent_id:"child", session_id:"ms", transcript_path:$tp, tool_input:{subagent_type:"general-purpose", model:"opus"}}')
  if [[ $val == unset ]]; then env -u COMPAS_LEGACY AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" >/dev/null 2>&1 || rc=$?
  else env COMPAS_LEGACY="$val" AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" >/dev/null 2>&1 || rc=$?; fi
  n=$((n+1))
  if { [[ $exp == allow && $rc -ne 0 ]] || [[ $exp == deny && $rc -ne 2 ]]; }; then f=$((f+1)); echo "FAIL mode COMPAS_LEGACY=[$val] want=$exp rc=$rc"; fi
}
ms allow unset; ms allow ''; ms allow 0; ms allow true; ms allow yes; ms allow ' 1'; ms allow '1 '
ms deny 1
# Child calls write no state.
must cmp -s "$T/scratch-cs1.before" "$COMPAS_STATE_DIR/cs1.json"
# F4 (spec Definitions, Hardened transcript reader: NUL refused): a NUL in transcript_path is refused before extraction.
# Bash would drop the NUL and read the path without it, so a valid transcript followed by \u0000 must be denied (TRACK:
# message), and compas.sh transcript-label --payload must print no label for the same payload (gate and reader agree).
nulcall() { # SID TRANSCRIPT: child haiku call (cs1, t:a at strikes 0 would allow) whose transcript_path ends in a NUL escape.
  local payload
  payload=$(jq -nc --arg s "$1" --arg tp "$2" '{agent_id:"child", session_id:$s, transcript_path:($tp + "\u0000"), tool_input:{subagent_type:"general-purpose", model:"haiku"}}')
  AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" >/dev/null 2>"$T/nerr"
}
nulcall cs1 "$A"; got=$?
n=$((n+1)); [[ $got == 2 ]] || { f=$((f+1)); echo "FAIL F4: NUL after a valid transcript path not refused (rc=$got)"; }
n=$((n+1)); grep -q 'TRACK:' "$T/nerr" || { f=$((f+1)); echo "FAIL F4: NUL refusal does not name the TRACK: marker: $(cat "$T/nerr")"; }
n=$((n+1)); grep -q 'known labels' "$T/nerr" || { f=$((f+1)); echo "FAIL F4: NUL refusal does not name the known labels: $(cat "$T/nerr")"; }
n=$((n+1)); grep -q 'NUL' "$T/nerr" || { f=$((f+1)); echo "FAIL F4: NUL refusal does not name the NUL byte: $(cat "$T/nerr")"; }
nulcall cs1 "$T/projects/a"; got=$?
n=$((n+1)); [[ $got == 2 ]] || { f=$((f+1)); echo "FAIL F4: NUL inside a transcript path not refused (rc=$got)"; }
f4p=$(jq -nc --arg tp "$A" '{agent_id:"child", session_id:"cs1", transcript_path:($tp + "\u0000")}')
f4out=$(bash "$(dirname -- "$G")/compas.sh" transcript-label --payload <<<"$f4p" 2>/dev/null)
n=$((n+1)); [[ -z $f4out ]] || { f=$((f+1)); echo "FAIL F4: reader printed a label for a NUL path: $f4out"; }

# P (re-gate 6, parity): the gate and compas.sh pretool must give the same allow/deny for the same payload. Every decoded or
# raw NUL in any field is denied by BOTH, and each denial is one stderr line. The old gate read session_id (and the other
# extracted fields) past the NUL: s\u00001 became s1 and was allowed on s1 state while compas.sh denied it.
cst s1 '{"t:a":{"phase":"execute","strikes":0}}'
CG=$(dirname -- "$G")/compas.sh
pr() { # NAME FILE WANT(allow|deny)
  local gr cr
  AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <"$2" >/dev/null 2>"$T/pg.err"; gr=$?
  bash "$CG" pretool <"$2" >/dev/null 2>"$T/pc.err"; cr=$?
  n=$((n+1))
  if [[ $3 == allow ]]; then
    [[ $gr == 0 && $cr == 0 ]] || { f=$((f+1)); echo "FAIL parity $1: want allow, gate=$gr compas=$cr: $(cat "$T/pg.err") / $(cat "$T/pc.err")"; }
  else
    [[ $gr == 2 && $cr == 2 ]] || { f=$((f+1)); echo "FAIL parity $1: want deny, gate=$gr compas=$cr: $(cat "$T/pg.err") / $(cat "$T/pc.err")"; }
    n=$((n+1)); [[ $(wc -l <"$T/pg.err") == 1 && $(wc -l <"$T/pc.err") == 1 ]] || { f=$((f+1)); echo "FAIL parity $1: stderr is not exactly one line"; }
  fi
}
cb='{"agent_id":"child","session_id":"cs1","transcript_path":"'"$A"'","cwd":"'"$T"'","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"do work"}}'
pv() { # NAME JQ_MUTATION WANT [BASE_JSON]: the base payload, mutated by a jq filter, as stdin.
  jq -c "$2" <<<"${4:-$cb}" >"$T/pin"; pr "$1" "$T/pin" "$3"
}
jq -c . <<<"$cb" >"$T/pin"; pr 'child base payload allowed by both' "$T/pin" allow
pv 'child trailing newline in session_id denied (exact id required)' '.session_id = "cs1\n"' deny
pv 'child session_id s\u00001' '.session_id = "s\u00001"' deny
pv 'child session_id trailing NUL' '.session_id = "cs1\u0000"' deny
pv 'child agent_id NUL' '.agent_id = "child\u0000"' deny
pv 'child subagent_type NUL' '.tool_input.subagent_type = "general-purpose\u0000"' deny
pv 'child model NUL' '.tool_input.model = "haiku\u0000"' deny
pv 'child prompt NUL in body' '.tool_input.prompt = "do work\u0000"' deny
pv 'child prompt NUL in marker line' '.tool_input.prompt = "TRACK: t:a\u0000\nbody"' deny
pv 'child prompt NUL in a later line' '.tool_input.prompt = "TRACK: t:a\nbody\u0000"' deny
pv 'child transcript_path NUL' '.transcript_path += "\u0000"' deny
pv 'child cwd NUL' '.cwd += "\u0000"' deny
pv 'child tool_name NUL' '.tool_name += "\u0000"' deny
pv 'child top-level key NUL' '. + {"x\u0000": 1}' deny
pv 'child tool_input key NUL' '.tool_input["z\u0000"] = 1' deny
mb='{"session_id":"cs1","cwd":"'"$T"'","tool_name":"Agent","tool_input":{"subagent_type":"Explore","model":"haiku","prompt":"TRACK: t:a\nbody"}}'
pv 'main session_id s\u00001' '.session_id = "s\u00001"' deny "$mb"
pv 'main subagent_type NUL' '.tool_input.subagent_type = "Explore\u0000"' deny "$mb"
pv 'main model NUL' '.tool_input.model = "haiku\u0000"' deny "$mb"
pv 'main prompt NUL' '.tool_input.prompt += "\u0000"' deny "$mb"
pv 'main cwd NUL' '.cwd += "\u0000"' deny "$mb"
# Raw NUL bytes (not escapes): the gate's stdin read must not drop them silently.
printf '%s\0' "$cb" >"$T/pin"; pr 'child raw NUL after the object' "$T/pin" deny
printf '%s\0%s' '{"agent_id":"child","session_id":"cs1' '","transcript_path":"'"$A"'","tool_input":{"subagent_type":"general-purpose","model":"haiku"}}' >"$T/pin"; pr 'child raw NUL inside session_id' "$T/pin" deny
printf '%s\0' "$mb" >"$T/pin"; pr 'main raw NUL after the object' "$T/pin" deny
# P2 (re-gate 7): trailing newline, CR, tab and space. Spec answer per field, asserted (not only agreement): session_id,
# subagent_type, model, tool_name and transcript_path must match exactly or be denied; a marker line is exact (one trailing
# CR allowed, nothing else); agent_id and cwd carry no allow/deny rule, so both must agree and allow.
mbase='{"session_id":"cs1","cwd":"'"$T"'","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"TRACK: t:a\nbody"}}'
jq -c . <<<"$mbase" >"$T/pin"; pr 'main base payload (execute, marker t:a) allowed by both' "$T/pin" allow
for suf in '\n' '\r' '\t' ' '; do
  pv "child session_id ends $suf" ".session_id += \"$suf\"" deny
  pv "child subagent_type ends $suf" ".tool_input.subagent_type += \"$suf\"" deny
  pv "child model ends $suf" ".tool_input.model += \"$suf\"" deny
  pv "child transcript_path ends $suf" ".transcript_path += \"$suf\"" deny
  pv "child tool_name ends $suf" ".tool_name += \"$suf\"" deny
  pv "child agent_id ends $suf (no rule: agree, allow)" ".agent_id += \"$suf\"" allow
  pv "child cwd ends $suf (no rule: agree, allow)" ".cwd += \"$suf\"" allow
  pv "main session_id ends $suf" ".session_id += \"$suf\"" deny "$mbase"
  pv "main subagent_type ends $suf" ".tool_input.subagent_type += \"$suf\"" deny "$mbase"
  pv "main model ends $suf" ".tool_input.model += \"$suf\"" deny "$mbase"
  pv "main tool_name ends $suf" ".tool_name += \"$suf\"" deny "$mbase"
done
# Marker line: exact "TRACK: <label>" with one optional trailing CR. Space and tab are not allowed.
pv 'child marker line ends CR allowed' '.tool_input.prompt = "TRACK: t:a\r\ndo work"' allow
pv 'child marker line ends tab denied' '.tool_input.prompt = "TRACK: t:a\t\ndo work"' deny
pv 'child marker line ends space denied' '.tool_input.prompt = "TRACK: t:a \ndo work"' deny
pv 'child body ends newline allowed (no marker rule for the body)' '.tool_input.prompt = "TRACK: t:a\ndo work\n"' allow
pv 'main marker line ends CR allowed' '.tool_input.prompt = "TRACK: t:a\r\nbody"' allow "$mbase"
pv 'main marker line ends tab denied' '.tool_input.prompt = "TRACK: t:a\t\nbody"' deny "$mbase"
pv 'main marker line ends space denied' '.tool_input.prompt = "TRACK: t:a \nbody"' deny "$mbase"
# Child transcript path with a trailing newline, CR, tab or space: the reader refuses it in both.
pv 'child transcript path with a trailing tab denied' ".transcript_path = \"$A\t\"" deny
# Re-gate 9 (learning FAIL): every unresolved child transcript denial names the known labels, including a missing or rejected
# transcript_path (spec Requirement 4). cs1 knows t:a t:b t:c t:v; a session with no valid compas state knows none.
KL='known labels: t:a t:b t:c t:v'
kchk deny cs1 '<none>' general-purpose haiku '' "$KL"
kchk deny cs1 '<num>' general-purpose haiku '' "$KL"
kchk deny cs1 projects/a.jsonl general-purpose haiku '' "$KL"
kchk deny cs1 "$T/outside/a.jsonl" general-purpose haiku '' "$KL"
kchk deny cs1 "$T/projects/missing.jsonl" general-purpose haiku '' "$KL"
kchk deny cs1 "$T/projects/none.jsonl" general-purpose haiku '' "$KL"
kchk deny cs1 "$A"$'\n' general-purpose haiku '' "$KL"
kchk deny cs4 "$A" general-purpose haiku '' 'known labels: none'
kchk deny cs5 "$A" general-purpose haiku '' 'known labels: none'
# Re-gate 10 (learning FAIL, fresh Grade 1 attempt; spec Requirements 3 and 4): every unresolved, unknown or mismatched
# denial names TRACK: <label> and the known labels, on each combination of session (cs1 present, cs4 absent, cs5 corrupt)
# x transcript x prompt label. kneed WANT SID TRANSCRIPT|<none> TYPE MODEL PROMPT NEEDLE...: a child call; every NEEDLE is
# in stderr. An unknown transcript label with a different prompt label is tested, not only the matching one.
kneed() {
  local exp=$1 sid=$2 tp=$3 type=$4 model=$5 prompt=$6 payload rc err nd
  shift 6
  payload=$(jq -nc --arg s "$sid" --arg tp "$tp" --arg t "$type" --arg m "$model" --arg p "$prompt" '
    {agent_id:"child", session_id:$s, tool_input:({subagent_type:$t, model:$m} + (if $p == "" then {} else {prompt:$p} end))}
    + (if $tp == "<none>" then {} else {transcript_path:$tp} end)')
  err=$(AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" 2>&1); rc=$?
  n=$((n+1))
  if { [[ $exp == allow && $rc -ne 0 ]] || [[ $exp == deny && $rc -ne 2 ]]; }; then
    f=$((f+1)); echo "FAIL r10 want=$exp sid=$sid tp=$tp prompt=[$prompt] rc=$rc: $err"
  fi
  for nd in "$@"; do
    n=$((n+1)); [[ $err == *"$nd"* ]] || { f=$((f+1)); echo "FAIL r10 sid=$sid tp=$tp prompt=[$prompt] lacks [$nd]: $err"; }
  done
}
r10lab() { if [[ $1 == cs1 ]]; then printf 'known labels: t:a t:b t:c t:v'; else printf 'known labels: none'; fi; }
R10Z=$T/projects/zz.jsonl; R10M=$T/projects/missing10.jsonl
for sid in cs1 cs4 cs5; do
  L=$(r10lab "$sid")
  for pr in '' $'TRACK: t:b\ndo work' $'TRACK: t:a\ndo work'; do
    kneed deny "$sid" '<none>' general-purpose haiku "$pr" 'TRACK: (unresolved)' "$L"
    kneed deny "$sid" projects/a.jsonl general-purpose haiku "$pr" 'TRACK: (unresolved)' "$L"
    kneed deny "$sid" "$R10M" general-purpose haiku "$pr" 'TRACK: (unresolved)' "$L"
  done
  for pr in '' $'TRACK: t:a\ndo work' $'TRACK: t:b\ndo work' $'TRACK: t:zz\ndo work'; do
    kneed deny "$sid" "$R10Z" general-purpose haiku "$pr" 'TRACK: t:zz' "$L"
  done
  # Known transcript label t:a with a different prompt label (cs1 names its entry; cs4 and cs5 have none).
  kneed deny "$sid" "$A" general-purpose haiku $'TRACK: t:b\ndo work' 'TRACK: t:a' "$L"
  kneed deny "$sid" "$A" general-purpose haiku $'TRACK: t:zz\ndo work' 'TRACK: t:a' "$L"
  [[ $sid != cs1 ]] && kneed deny "$sid" "$A" general-purpose haiku '' 'TRACK: t:a' "$L"
done
kneed allow cs1 "$A" general-purpose haiku $'TRACK: t:a\ndo work'
# Malformed marker (top level, before any state read): TRACK: and the labels, for each session; main thread too.
for sid in cs1 cs4 cs5; do
  # Re-gate 11 (disclosed change of this assertion): the child marker is judged after the transcript label (t:a here) and the
  # state, so the needles name TRACK: t:a and the state reason of each session. The unresolved-marker needle is retired.
  case $sid in
    cs1) mx='the child TRACK marker is not an exact valid label line' ;;
    cs4) mx='no compas state for session cs4' ;;
    cs5) mx='bad compas state for session cs5' ;;
  esac
  kneed deny "$sid" "$A" general-purpose haiku $'TRACK: t:a \ndo work' 'TRACK: t:a' "$mx" "$(r10lab "$sid")"
  p=$(jq -nc --arg s "$sid" '{session_id:$s, tool_name:"Agent", tool_input:{subagent_type:"Explore", model:"haiku", prompt:"TRACK: t:a \nbody"}}')
  err=$(AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$p" 2>&1); rc=$?
  n=$((n+1)); [[ $rc == 2 ]] || { f=$((f+1)); echo "FAIL r10 main malformed marker sid=$sid rc=$rc"; }
  for nd in 'TRACK:' "$(r10lab "$sid")"; do n=$((n+1)); [[ $err == *"$nd"* ]] || { f=$((f+1)); echo "FAIL r10 main malformed marker sid=$sid lacks [$nd]: $err"; }; done
done

# ---- Re-gate 11 (learning FAIL; spec Requirements 3, 4 and 10). (1) The child gate validates the WHOLE state with the rules
# compas.sh uses (state_ok), before any label or entry check. Every variant is a parity pair: the gate and `compas.sh pretool`
# give the same rc, one stderr line on deny (pr). The session is pv; its state file is written raw, so invalid JSON is possible.
PVA=$A
pvp() { jq -nc --arg tp "$PVA" --arg c "$T" '{agent_id:"child", session_id:"pv", transcript_path:$tp, cwd:$c, tool_name:"Agent", tool_input:{subagent_type:"general-purpose", model:"haiku", prompt:"TRACK: t:a\nbody"}}' >"$T/pin"; }
# pvcase NAME STATE_TEXT WANT [FILTER]: the raw state text is the pv state; the payload is the child call for t:a (haiku).
pvcase() { printf '%s' "$2" >"$COMPAS_STATE_DIR/pv.json"; pvp; jq -c "${4:-.}" "$T/pin" >"$T/pin2"; pr "$1" "$T/pin2" "$3"; }
# pvmut NAME WANT FILTER: the valid pv state (t:a execute, strikes 0) mutated by FILTER.
pvmut() { local s; s=$(jq -nc '{session_id:"pv", repo_tier:"unknown", tracks:{"t:a":{phase:"execute", strikes:0, explored:false, planned:false, executed:false, recon_pending:false, plan_pending:false, last_fail:null}}}' | jq -c "$3") && pvcase "$1" "$s" "$2"; }
pvmut 'pv valid state: child allowed by both' allow '.'
pvmut 'pv unknown entry key is allowed by both' allow '.tracks["t:a"].foo = 1'
pvmut 'pv sibling valid entry (strikes 3) is allowed by both' allow '.tracks["t:z"] = (.tracks["t:a"] | .strikes = 3)'
pvmut 'pv legacy:hex label is allowed by both' allow '.tracks["legacy:0123456789ab"] = .tracks["t:a"]'
pvmut 'pv without session_id denied by both' deny 'del(.session_id)'
pvmut 'pv session_id a number denied by both' deny '.session_id = 5'
pvmut 'pv without repo_tier denied by both' deny 'del(.repo_tier)'
pvmut 'pv repo_tier a number denied by both' deny '.repo_tier = 1'
pvmut 'pv tracks an array denied by both' deny '.tracks = []'
pvmut 'pv t:a explored a string denied by both' deny '.tracks["t:a"].explored = "yes"'
pvmut 'pv t:a planned missing denied by both' deny 'del(.tracks["t:a"].planned)'
pvmut 'pv t:a recon_pending a string denied by both' deny '.tracks["t:a"].recon_pending = "no"'
pvmut 'pv t:a strikes -1 denied by both' deny '.tracks["t:a"].strikes = -1'
pvmut 'pv t:a strikes 1.5 denied by both' deny '.tracks["t:a"].strikes = 1.5'
pvmut 'pv t:a strikes a string denied by both' deny '.tracks["t:a"].strikes = "0"'
pvmut 'pv t:a phase bogus denied by both' deny '.tracks["t:a"].phase = "bogus"'
pvmut 'pv t:a last_fail bad class denied by both' deny '.tracks["t:a"].last_fail = {class:"bogus", open:true}'
pvmut 'pv t:a last_fail open a string denied by both' deny '.tracks["t:a"].last_fail = {class:"counted", open:"yes"}'
pvmut 'pv t:a legacy_label a number denied by both' deny '.tracks["t:a"].legacy_label = 5'
pvmut 'pv sibling phase bogus denied by both' deny '.tracks["t:z"] = (.tracks["t:a"] | .phase = "bogus")'
pvmut 'pv sibling strikes a string denied by both' deny '.tracks["t:z"] = (.tracks["t:a"] | .strikes = "x")'
pvmut 'pv label with a space denied by both' deny '.tracks["bad label"] = .tracks["t:a"]'
pvmut 'pv label "." denied by both' deny '.tracks["."] = .tracks["t:a"]'
pvmut 'pv label of 65 characters denied by both' deny '.tracks[("t:" + ("a" * 63))] = .tracks["t:a"]'
# Re-gate 12: three more distinct mutations (the table had 23 mutations plus the baseline; it now has 26 mutations plus the baseline).
pvmut 'pv t:a last_fail without open denied by both' deny '.tracks["t:a"].last_fail = {class:"counted"}'
pvmut 'pv t:a phase quarantine with no marker denied by both' deny '.tracks["t:a"].phase = "quarantine"'
pvmut 'pv t:a closed counted FAIL allowed by both' allow '.tracks["t:a"].last_fail = {class:"counted", open:false}'
pvcase 'pv top-level array denied by both' '[]' deny
pvcase 'pv invalid JSON denied by both' '{' deny
pvcase 'pv empty state file denied by both' '' deny
pvcase 'pv two JSON objects denied by both' '{"session_id":"pv"} {"session_id":"pv"}' deny

# (2) The malformed child marker is judged on the ordered child path, after the transcript label, the state presence and
# validity, and the unknown-label check (re-gate 11). Needles marked ! must be ABSENT from stderr (the marker reason must not
# pre-empt the earlier denial). Pairs: transcript (none, missing, zz, good) x state (cs1 present, cs4 absent, cs5 corrupt).
MAL=$'TRACK: t:a \ndo work'
# kmal SID TRANSCRIPT|<none> NEEDLE...: a child call with the malformed marker; NEEDLE must be in stderr, !NEEDLE must not.
kmal() {
  local sid=$1 tp=$2 payload rc err nd
  shift 2
  payload=$(jq -nc --arg s "$sid" --arg tp "$tp" --arg p "$MAL" '
    {agent_id:"child", session_id:$s, tool_input:{subagent_type:"general-purpose", model:"haiku", prompt:$p}}
    + (if $tp == "<none>" then {} else {transcript_path:$tp} end)')
  err=$(AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <<<"$payload" 2>&1); rc=$?
  n=$((n+1)); [[ $rc == 2 ]] || { f=$((f+1)); echo "FAIL r11 malformed sid=$sid tp=$tp rc=$rc: $err"; }
  for nd in "$@"; do
    if [[ $nd == !* ]]; then
      n=$((n+1)); [[ $err != *"${nd#!}"* ]] || { f=$((f+1)); echo "FAIL r11 malformed sid=$sid tp=$tp names [${nd#!}] too early: $err"; }
    else
      n=$((n+1)); [[ $err == *"$nd"* ]] || { f=$((f+1)); echo "FAIL r11 malformed sid=$sid tp=$tp lacks [$nd]: $err"; }
    fi
  done
}
NOTMARK='not an exact valid label line'
kmal cs1 '<none>' 'TRACK: (unresolved)' 'no resolvable transcript label' "!$NOTMARK" '!must be exactly'
kmal cs1 "$R10M" 'TRACK: (unresolved)' 'no resolvable transcript label' "!$NOTMARK" '!must be exactly'
kmal cs1 "$R10Z" 'TRACK: t:zz' 'unknown label' "!$NOTMARK" '!must be exactly'
kmal cs1 "$A" 'TRACK: t:a' "$NOTMARK" '!must be exactly'
kmal cs4 '<none>' 'TRACK: (unresolved)' 'no resolvable transcript label' "!$NOTMARK"
kmal cs4 "$A" 'TRACK: t:a' 'no compas state' "!$NOTMARK" '!must be exactly'
kmal cs5 "$A" 'TRACK: t:a' 'bad compas state' "!$NOTMARK" '!must be exactly'
kmal cs5 "$R10Z" 'TRACK: t:zz' 'bad compas state' "!$NOTMARK" '!must be exactly'

# (3) A marker of "." or ".." is not a label on either gate: the main thread (Explore, always allowed otherwise) and a child.
for mk in 'TRACK: .' 'TRACK: ..'; do
  jq -nc --arg p "$mk"$'\nbody' --arg c "$T" '{session_id:"cs1", cwd:$c, tool_name:"Agent", tool_input:{subagent_type:"Explore", model:"haiku", prompt:$p}}' >"$T/pin"
  pr "main [$mk] marker denied by both" "$T/pin" deny
  jq -nc --arg p "$mk"$'\nbody' --arg c "$T" '{session_id:"cs1", cwd:$c, tool_name:"Agent", tool_input:{subagent_type:"general-purpose", model:"haiku", prompt:$p}}' >"$T/pin"
  pr "main general-purpose [$mk] marker denied by both" "$T/pin" deny
  pv "child [$mk] marker denied by both" ".tool_input.prompt = \"$mk\\nbody\"" deny
done

# ---- Re-gate 12 (Teacher FAIL, finding 1): every child denial that relates to the transcript or its label names TRACK: and the
# known labels, on BOTH gates, with the same decision. tabc NAME FILE NEEDLE: both deny (rc 2); each stderr names TRACK: and NEEDLE.
# NEEDLE is "known labels: t:a" when session pv has a valid state, and "known labels: none" when the session has no state
# or its id is invalid or absent. The child is pv's t:a (transcript A) unless the case says otherwise.
tabc() {
  local gr cr side nd
  AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <"$2" >/dev/null 2>"$T/tg.err"; gr=$?
  bash "$CG" pretool <"$2" >/dev/null 2>"$T/tc.err"; cr=$?
  n=$((n+1)); [[ $gr == 2 && $cr == 2 ]] || { f=$((f+1)); echo "FAIL tabc $1: want deny, gate=$gr compas=$cr"; }
  for side in tg tc; do
    for nd in 'TRACK:' "$3"; do
      n=$((n+1)); [[ $(cat "$T/$side.err") == *"$nd"* ]] || { f=$((f+1)); echo "FAIL tabc $1 $side lacks [$nd]: $(cat "$T/$side.err")"; }
    done
  done
}
PS_OK='{"session_id":"pv","repo_tier":"unknown","tracks":{"t:a":{"phase":"execute","strikes":0,"explored":false,"planned":false,"executed":false,"recon_pending":false,"plan_pending":false,"last_fail":null}}}'
printf '%s' "$PS_OK" >"$COMPAS_STATE_DIR/pv.json"
pvp; jq -c . "$T/pin" >"$T/tbase.json"
jq -c '.session_id="pw" | .tool_input.model="opus"' "$T/tbase.json" >"$T/t_ladder.json"
printf '%s' '{"session_id":"pw","repo_tier":"unknown","tracks":{"t:a":{"phase":"execute","strikes":1,"explored":false,"planned":false,"executed":false,"recon_pending":false,"plan_pending":false,"last_fail":null}}}' >"$COMPAS_STATE_DIR/pw.json"
{ cat "$T/tbase.json"; printf '\000\n'; } >"$T/t_raw.json"
jq -c '.transcript_path += "\u0000"' "$T/tbase.json" >"$T/t_nul_tp.json"
jq -c '.tool_input.prompt += "\u0000"' "$T/tbase.json" >"$T/t_nul_pr.json"
jq -c '.session_id = "p v"' "$T/tbase.json" >"$T/t_badsid.json"
jq -c 'del(.session_id)' "$T/tbase.json" >"$T/t_nosid.json"
jq -c '.session_id="cs4"' "$T/tbase.json" >"$T/t_cs4.json"
{ cat "$T/t_cs4.json"; printf '\000\n'; } >"$T/t_cs4_raw.json"
jq -c '.session_id="cs4" | .transcript_path += "\u0000"' "$T/tbase.json" >"$T/t_cs4_nul.json"
# Raw NUL after a valid object: the labels must come from the session id that the text carries (pv, state valid).
tabc 'raw NUL in stdin names TRACK and t:a' "$T/t_raw.json" 'known labels: t:a'
tabc 'escaped NUL in transcript_path names TRACK and t:a' "$T/t_nul_tp.json" 'known labels: t:a'
tabc 'escaped NUL in prompt names TRACK and t:a' "$T/t_nul_pr.json" 'known labels: t:a'
tabc 'invalid session id names TRACK and no labels' "$T/t_badsid.json" 'known labels: none'
tabc 'missing session id names TRACK and no labels' "$T/t_nosid.json" 'known labels: none'
tabc 'compas-mode ladder denial names TRACK and t:a' "$T/t_ladder.json" 'known labels: t:a'
tabc 'raw NUL, session with no state, names TRACK and no labels' "$T/t_cs4_raw.json" 'known labels: none'
tabc 'escaped NUL, session with no state, names TRACK and no labels' "$T/t_cs4_nul.json" 'known labels: none'

# ---- Re-gate 13 (Teacher FAIL, finding 1 repeated, COUNTED STRIKE 2): a generated table, from the denial-site enumeration
# below, over (denial cause) x (state: valid with t:a / absent / corrupt) x (transcript: good / absent file / no marker /
# no field). Every row asserts, for BOTH the gate and `compas.sh pretool`: rc 2, ONE stderr line, `TRACK:` and the exact
# `known labels: t:a|none` that the spec requires. Denial sites (grep of `exit 2` / deny in compas.sh pretool and the gate in
# compas mode), classified:
#   child Agent/Task, pre-resolution (TRACK: (unresolved) + labels required, Req 4): non-object tool_input; subagent_type
#     Explore/Plan/other/non-string; model invalid/missing; empty, absent, non-string, invalid-character or NUL-bearing session id;
#     raw and escaped NUL; payload-level denials that still carry a recognisable Agent call.
#   child Agent/Task, post-resolution (TRACK: <label> + labels): no transcript label, no/bad state, unknown label, bad marker,
#     label mismatch, phase, ladder. Covered here for the no-label/no-state/bad-state overlaps and by kmal/tabc/pv* above.
#   main-thread Agent/Task (Req 3 requires TRACK: for marker/label/quarantine denials; non-object tool_input is a missing
#     marker): covered by one row here and by the main-thread groups above.
#   EXCLUDED, with the spec reason: Bash/Write/Edit/MultiEdit/NotebookEdit guards (Req 8 and 12: tools other than Agent/Task keep
#     separate guards and need no track marker); tool_name not a plain name (not identifiably an Agent call); malformed JSON,
#     non-object or concatenated stdin and empty stdin (no session may be inferred, so no TRACK and no labels: accurate
#     `bad payload` note only); gate main-thread phase-agnostic allowlist denials (agent type/model, Codex unavailable: the gate
#     does not decide the marker, compas.sh does, Req 3); CLI subcommand denials (phase/reset/learning/init: not hook calls).
ovl() { # NAME FILE LABELS [JQ_FORBID_NOTE]: both scripts deny (rc 2), one stderr line each, TRACK: and "known labels: LABELS".
  local gr cr side
  AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <"$2" >/dev/null 2>"$T/tg.err"; gr=$?
  bash "$CG" pretool <"$2" >/dev/null 2>"$T/tc.err"; cr=$?
  n=$((n+1)); [[ $gr == 2 && $cr == 2 ]] || { f=$((f+1)); echo "FAIL ovl $1: want deny, gate=$gr compas=$cr"; }
  for side in tg tc; do
    n=$((n+1)); [[ $(wc -l <"$T/$side.err") == 1 ]] || { f=$((f+1)); echo "FAIL ovl $1 $side: not one stderr line: $(cat "$T/$side.err")"; }
    n=$((n+1)); [[ $(cat "$T/$side.err") == *'TRACK:'* ]] || { f=$((f+1)); echo "FAIL ovl $1 $side lacks TRACK: $(cat "$T/$side.err")"; }
    n=$((n+1)); [[ $(cat "$T/$side.err") == *"known labels: $3"* ]] || { f=$((f+1)); echo "FAIL ovl $1 $side lacks [known labels: $3]: $(cat "$T/$side.err")"; }
  done
}
cst pv '{"t:a":{"phase":"execute","strikes":0}}'
rm -f "$COMPAS_STATE_DIR/pn.json"; printf '{' >"$COMPAS_STATE_DIR/pc.json"
OT=(); OTN=()
OT+=("$A" "$T/projects/zz-missing.jsonl" "$T/projects/none.jsonl" ""); OTN+=(good absent nomarker nofield)
CAUSES=(
  'type=Bash|.tool_input.subagent_type="Bash"'
  'type=Explore|.tool_input.subagent_type="Explore"'
  'type=Plan|.tool_input.subagent_type="Plan"'
  'type=empty|.tool_input.subagent_type=""'
  'type=number|.tool_input.subagent_type=5'
  'type=missing|del(.tool_input.subagent_type)'
  'model=bad|.tool_input.model="gpt-9"'
  'model=empty|.tool_input.model=""'
  'model=missing|del(.tool_input.model)'
  'model=number|.tool_input.model=5'
  'tool_input=string|.tool_input="x"'
  'tool_input=missing|del(.tool_input)'
  'valid-payload|.'
)
for st in pv pn pc; do
  [[ $st == pv ]] && lb=t:a || lb=none
  for ti in 0 1 2 3; do
    for c in "${CAUSES[@]}"; do
      cn=${c%%|*}; cj=${c#*|}
      [[ $cn == valid-payload && $st == pv && $ti == 0 ]] && continue
      jq -c --arg s "$st" --arg tp "${OT[$ti]}" "${cj} | .session_id=\$s | if \$tp == \"\" then del(.transcript_path) else .transcript_path=\$tp end" "$T/tbase.json" >"$T/ov.json"
      ovl "$cn state=$st transcript=${OTN[$ti]}" "$T/ov.json" "$lb"
    done
  done
done
# Session id causes: NO session id may select another session's state, so the labels are none even though s1 has t:a.
for ti in 0 1 2 3; do
  jqt='if $tp == "" then del(.transcript_path) else .transcript_path=$tp end'
  jq -c --arg tp "${OT[$ti]}" ".session_id=\"\" | $jqt" "$T/tbase.json" >"$T/ov.json"; ovl "empty session id transcript=${OTN[$ti]}" "$T/ov.json" none
  jq -c --arg tp "${OT[$ti]}" "del(.session_id) | $jqt" "$T/tbase.json" >"$T/ov.json"; ovl "absent session id transcript=${OTN[$ti]}" "$T/ov.json" none
  jq -c --arg tp "${OT[$ti]}" ".session_id=5 | $jqt" "$T/tbase.json" >"$T/ov.json"; ovl "non-string session id transcript=${OTN[$ti]}" "$T/ov.json" none
  jq -c --arg tp "${OT[$ti]}" ".session_id=\"s 1\" | $jqt" "$T/tbase.json" >"$T/ov.json"; ovl "invalid-char session id transcript=${OTN[$ti]}" "$T/ov.json" none
  jq -c --arg tp "${OT[$ti]}" ".session_id=\"s\\u00001\" | $jqt" "$T/tbase.json" >"$T/ov.json"; ovl "escaped-NUL session id s<NUL>1 transcript=${OTN[$ti]}" "$T/ov.json" none
  jq -c --arg tp "${OT[$ti]}" ".session_id=\"s#1\" | $jqt" "$T/tbase.json" | tr '#' '\000' >"$T/ov.json"; ovl "raw-NUL session id s<NUL>1 transcript=${OTN[$ti]}" "$T/ov.json" none
  jq -c --arg tp "${OT[$ti]}" ".session_id=\"pv#\" | $jqt" "$T/tbase.json" | tr '#' '\000' >"$T/ov.json"; ovl "raw-NUL session id pv<NUL> transcript=${OTN[$ti]}" "$T/ov.json" none
  { jq -c --arg tp "${OT[$ti]}" "$jqt" "$T/tbase.json"; printf '\000\n'; } >"$T/ov.json"; ovl "raw trailing NUL, pv valid transcript=${OTN[$ti]}" "$T/ov.json" t:a
done
# s1 really holds t:a (the NUL rows above would show it if the NUL were stripped before the id was read).
n=$((n+1)); [[ $(jq -r '.tracks|keys[]' "$COMPAS_STATE_DIR/s1.json") == t:a ]] || { f=$((f+1)); echo "FAIL ovl: s1 fixture"; }
# Main-thread Agent with a non-object tool_input is a missing marker: TRACK: and the labels (Req 3), on both scripts.
jq -c 'del(.agent_id) | .tool_input="x" | .session_id="pv"' "$T/tbase.json" >"$T/ov.json"; ovl "main non-object tool_input" "$T/ov.json" t:a
# Malformed stdin: no session may be inferred, and the note must not claim a NUL (finding 3). rc 2, one line, no labels.
mal() { # NAME FILE: both deny, one line each, no NUL claim, no TRACK labels inferred from the text.
  local gr cr side
  AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <"$2" >/dev/null 2>"$T/tg.err"; gr=$?
  bash "$CG" pretool <"$2" >/dev/null 2>"$T/tc.err"; cr=$?
  n=$((n+1)); [[ $gr == 2 && $cr == 2 ]] || { f=$((f+1)); echo "FAIL mal $1: want deny, gate=$gr compas=$cr"; }
  for side in tg tc; do
    n=$((n+1)); [[ $(wc -l <"$T/$side.err") == 1 ]] || { f=$((f+1)); echo "FAIL mal $1 $side: not one line: $(cat "$T/$side.err")"; }
    n=$((n+1)); [[ $(cat "$T/$side.err") != *NUL* ]] || { f=$((f+1)); echo "FAIL mal $1 $side claims NUL: $(cat "$T/$side.err")"; }
    n=$((n+1)); [[ $(cat "$T/$side.err") != *'known labels: t:a'* ]] || { f=$((f+1)); echo "FAIL mal $1 $side inferred a session: $(cat "$T/$side.err")"; }
  done
}
# ---- Gate 15 (mutation sweep): every track_deny site of the gate is pinned by a row that names TRACK: <label> and the labels.
# gonly NAME FILE TRACK_TEXT LABELS_TEXT: the gate alone (PATH may be shimmed by the caller via SHIMPATH): rc 2, ONE stderr line.
gonly() {
  local gr
  PATH=${SHIMPATH:-$PATH} AGENT_GATE_PLUGIN_ROOT="$T/installed" bash "$G" <"$2" >/dev/null 2>"$T/tg.err"; gr=$?
  n=$((n+1)); [[ $gr == 2 ]] || { f=$((f+1)); echo "FAIL gonly $1: want deny, rc=$gr"; }
  n=$((n+1)); [[ $(wc -l <"$T/tg.err") == 1 ]] || { f=$((f+1)); echo "FAIL gonly $1: not one stderr line: $(cat "$T/tg.err")"; }
  n=$((n+1)); [[ $(cat "$T/tg.err") == *"$3"* ]] || { f=$((f+1)); echo "FAIL gonly $1 lacks [$3]: $(cat "$T/tg.err")"; }
  n=$((n+1)); [[ $(cat "$T/tg.err") == *"$4"* ]] || { f=$((f+1)); echo "FAIL gonly $1 lacks [$4]: $(cat "$T/tg.err")"; }
}
cst pz '{"t:a":{"phase":"verify","strikes":0},"t:b":{"phase":"execute","strikes":0}}'
jq -c '.session_id="pz"' "$T/tbase.json" >"$T/gz.json"
# Labelled child call on an entry that is not in execute (gate: compas_rank phase check; compas.sh child_dispatch parity).
ovl 'gate15 labelled child on a verify entry' "$T/gz.json" 't:a t:b'
n=$((n+1)); grep -qF 'TRACK: t:a; child call is refused' "$T/tg.err" && grep -qF 'TRACK: t:a; child call is refused' "$T/tc.err" || { f=$((f+1)); echo "FAIL gate15 phase refusal does not name TRACK: t:a"; }
# Empty and whitespace-only stdin cannot be classified: TRACK: (unresolved) and no labels (gate final classification site).
: >"$T/g_empty.json"; printf ' \n' >"$T/g_blank.json"
gonly 'gate15 empty stdin' "$T/g_empty.json" 'TRACK: (unresolved)' 'known labels: none'
gonly 'gate15 blank stdin' "$T/g_blank.json" 'TRACK: (unresolved)' 'known labels: none'
# A jq that cannot read the entry (real fault: the `jq -er --arg` entry read fails) still names TRACK: t:a and the labels.
REALJQ=$(command -v jq); mkdir -p "$T/shim"; printf '#!/bin/bash\n[[ $1 == -er && $2 == --arg ]] && exit 1\nexec %s "$@"\n' "$REALJQ" >"$T/shim/jq"; chmod +x "$T/shim/jq"
jq -c '.session_id="pz" | .tool_input.prompt="body"' "$T/tbase.json" >"$T/gz2.json"
SHIMPATH=$T/shim:$PATH gonly 'gate15 entry read failure' "$T/gz2.json" 'TRACK: t:a; bad compas entry' 'known labels: t:a t:b'
rm -f "$T/shim/jq"
# transcript_path with a NUL (compas_rank NUL guard) is unreachable from a real call: the earlier escaped-NUL scan of the whole
# payload (every string except the two subagent-stop text fields) already refuses it (see the F4 and tabc rows above).

jq -c '.session_id="pv"' "$T/tbase.json" >"$T/okp.json"
head -c 60 "$T/okp.json" >"$T/mal1.json"; mal 'truncated mid-object' "$T/mal1.json"
head -c 20 "$T/okp.json" >"$T/mal2.json"; mal 'truncated inside session_id' "$T/mal2.json"
head -c -2 "$T/okp.json" >"$T/mal3.json"; mal 'truncated before closing brace' "$T/mal3.json"
printf 'garbage' >"$T/mal4.json"; mal 'not JSON' "$T/mal4.json"
{ cat "$T/okp.json"; cat "$T/okp.json"; } >"$T/mal5.json"; mal 'two concatenated objects' "$T/mal5.json"
printf '[1,2]' >"$T/mal6.json"; mal 'JSON array' "$T/mal6.json"
fi
echo "cases=$n fail=$f"
[[ $f -eq 0 ]]
