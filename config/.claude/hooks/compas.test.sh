#!/usr/bin/env bash
# Table test for compas.sh, Phase 2 scope: state model, label validator, legacy migration (spec Requirement 2),
# transcript-label reader and per-track `phase`. Usage: compas.test.sh [path-to-compas]
G=${1:-$(dirname "$0")/compas.sh}; G=$(realpath -- "$G")
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export COMPAS_STATE_DIR=$T/compas ROUTER_STATE_DIR=$T/router ROUTER_TRANSCRIPT_ROOT=$T/projects
mkdir -p "$T/projects" "$T/scratch"
n=0; f=0
fail() { f=$((f+1)); echo "FAIL $*"; }
# rc EXPECTED NAME CMD...: runs CMD with stdin from /dev/null; stdout and stderr go to $T/scratch/{out,err}.
rc() { local exp=$1 name=$2 got; shift 2; "$@" >"$T/scratch/out" 2>"$T/scratch/err" </dev/null; got=$?; n=$((n+1)); [[ $got == "$exp" ]] || fail "$name expected rc=$exp got=$got: $(cat "$T/scratch/err")"; }
# check NAME CMD...: passes when CMD succeeds.
check() { local name=$1; shift; n=$((n+1)); "$@" >/dev/null 2>&1 || fail "$name"; }
# ok_state NAME SID FILTER: jq FILTER holds on the whole compas state of SID.
ok_state() { n=$((n+1)); jq -e "$3" "$COMPAS_STATE_DIR/$2.json" >/dev/null 2>&1 || fail "$1: $3"; }
# ok_entry NAME SID KEY FILTER: jq FILTER holds on .tracks[KEY] of the compas state of SID.
ok_entry() { n=$((n+1)); jq -e --arg k "$3" ".tracks[\$k] | $4" "$COMPAS_STATE_DIR/$2.json" >/dev/null 2>&1 || fail "$1 [$3]: $4"; }
# same_legacy NAME SID KEY [nophase]: phase, strikes and flags of KEY equal the legacy values (absent flags are false).
same_legacy() {
  local pc='$e.phase == $o.phase and'
  [[ ${4:-} == nophase ]] && pc=
  n=$((n+1))
  jq -e --arg k "$3" --slurpfile L "$ROUTER_STATE_DIR/$2.json" ".tracks[\$k] as \$e | \$L[0] as \$o
    | $pc \$e.strikes == \$o.strikes and \$e.explored == (\$o.explored // false) and \$e.planned == (\$o.planned // false)
    and \$e.executed == (\$o.executed // false) and \$e.recon_pending == (\$o.recon_pending // false)
    and \$e.plan_pending == (\$o.plan_pending // false)" "$COMPAS_STATE_DIR/$2.json" >/dev/null 2>&1 || fail "$1: legacy values not preserved [$3]"
}
# legacy_same NAME SID: the legacy router state file is byte-identical to the copy taken when it was seeded.
legacy_same() { n=$((n+1)); cmp -s "$T/scratch/legacy.copy" "$ROUTER_STATE_DIR/$2.json" || fail "$1: legacy file changed"; }
# no_escape NAME [ORIGINAL_LABEL...]: the WHOLE tree under $T (except the scratch, projects and outside fixtures) holds only
# the two state dirs with whitelisted names (compas: <sid>.json/.lock, quarantine/<valid key>.json/.lock; router: <sid>.json),
# and nothing is named after an out-of-range original label (state dir, quarantine dir, beside either, with or without
# a .json/.lock suffix, including the traversal forms).
no_escape() {
  local name=$1 p rel L bad= ok='^(compas|compas/[A-Za-z0-9_-]{1,128}\.(json|lock)|compas/quarantine|compas/quarantine/[A-Za-z0-9._:-]{1,64}\.(json|lock)|router|router/[A-Za-z0-9_-]{1,128}\.json)$'
  shift; n=$((n+1))
  while IFS= read -r -d '' p; do
    rel=${p#"$T"/}
    [[ $rel =~ $ok ]] || bad="$bad [$rel]"
  done < <(find "$T" -mindepth 1 \( -path "$T/scratch" -o -path "$T/projects" -o -path "$T/outside" \) -prune -o -print0)
  for L in "$@"; do
    for p in "$COMPAS_STATE_DIR/quarantine/$L" "$COMPAS_STATE_DIR/quarantine/$L.json" "$COMPAS_STATE_DIR/quarantine/$L.lock" \
      "$COMPAS_STATE_DIR/$L" "$COMPAS_STATE_DIR/$L.json" "$COMPAS_STATE_DIR/$L.lock" "$T/$L" "$T/$L.json" "$ROUTER_STATE_DIR/$L"; do
      [[ $L == . || $L == .. ]] && [[ $p != *.json && $p != *.lock ]] && continue # the bare dot names are the directories themselves
      [[ -e $p || -L $p ]] && bad="$bad [forbidden original-label path exists: $p]"
    done
  done
  [[ -z $bad ]] || fail "$name: unexpected files in the state tree:$bad"
}
reset_dirs() { rm -rf "$COMPAS_STATE_DIR" "$ROUTER_STATE_DIR"; }
# seed SID JSON: writes a legacy router.sh state and keeps a copy to compare against.
seed() { mkdir -p "$ROUTER_STATE_DIR"; printf '%s' "$2" >"$ROUTER_STATE_DIR/$1.json"; cp "$ROUTER_STATE_DIR/$1.json" "$T/scratch/legacy.copy"; }
# lgj JSON_OBJECT: a valid legacy router.sh state with the given fields merged in (no recon_pending, no plan_pending).
lgj() { jq -nc --argjson x "$1" '{phase:"execute",explored:false,planned:false,executed:false,repo_tier:"unknown",strikes:0,session_id:"s1"} + $x'; }
# lgk JSON: a legacy state whose plan_phase is the JSON value JSON (string, number, ...).
lgk() { lgj "{\"plan_phase\": $1}"; }
# hk STRING: the legacy:<hex12> key for a string (sha256 over the exact bytes, no trailing newline).
hk() { printf 'legacy:%s' "$(printf '%s' "$1" | sha256sum | cut -c1-12)"; }
# mig NAME EXPECTED_RC SID LEGACY_JSON: fresh dirs, seed the legacy state, run init; checks rc and that the legacy file is untouched.
mig() {
  reset_dirs; seed "$3" "$4"
  rc "$2" "$1 rc" bash "$G" init --session "$3"
  legacy_same "$1" "$3"
}
# nonimp NAME LEGACY_JSON: a non-importable legacy state: init exits 0, prints one note, writes no compas state.
nonimp() {
  reset_dirs; seed s1 "$2"
  rc 0 "$1 init" bash "$G" init --session s1
  n=$((n+1)); [[ $(grep -c . "$T/scratch/err") == 1 && $(grep -c 'not importable' "$T/scratch/err") == 1 ]] || fail "$1: init expected exactly one not-importable note: $(cat "$T/scratch/err")"
  check "$1: no compas state" test ! -e "$COMPAS_STATE_DIR/s1.json"
  legacy_same "$1" s1
  # `phase` against the same legacy state: legacy reading never aborts (exit 0), exactly ONE note, no state, no entry.
  rc 0 "$1 phase" bash "$G" phase --session s1 t:p1
  n=$((n+1)); [[ $(grep -c . "$T/scratch/err") == 1 && $(grep -c 'not importable' "$T/scratch/err") == 1 ]] || fail "$1: phase expected exactly one not-importable note: $(cat "$T/scratch/err")"
  check "$1: phase wrote no compas state" test ! -e "$COMPAS_STATE_DIR/s1.json"
  legacy_same "$1 after phase" s1
}
TR=$T/projects/tr; mkdir -p "$TR" "$T/outside"
rec() { jq -nc --arg c "$1" '{type: "user", message: {role: "user", content: $c}}'; }
# tlcase NAME EXPECTED PATH: the reader prints EXPECTED (empty = unresolved) and exits 0.
tlcase() {
  local got rc_got
  got=$(timeout 10 bash "$G" transcript-label "$3" 2>/dev/null); rc_got=$?
  n=$((n+1)); [[ $rc_got == 0 && $got == "$2" ]] || fail "reader $1: want='$2' got='$got' rc=$rc_got"
}

# ---- State model, phase per track, sessions (Requirement 1, Requirement 8) ----
rc 0 'init fresh' bash "$G" init --session s1
check 'fresh state exists' test -f "$COMPAS_STATE_DIR/s1.json"
ok_state 'fresh shape' s1 '.session_id == "s1" and .repo_tier == "unknown" and .tracks == {}'
rc 0 'phase t:p1 new label' bash "$G" phase --session s1 t:p1
ok_entry 'new entry' s1 't:p1' '.phase == "execute" and .strikes == 0 and .explored == false and .planned == false and .executed == false and .recon_pending == false and .plan_pending == false and .last_fail == null'
jq '.tracks["t:p1"].strikes = 2 | .tracks["t:p1"].phase = "verify"' "$COMPAS_STATE_DIR/s1.json" >"$T/scratch/s" && mv "$T/scratch/s" "$COMPAS_STATE_DIR/s1.json"
rc 0 'phase t:p2 new label next to t:p1' bash "$G" phase --session s1 t:p2
ok_entry 'other track untouched' s1 't:p1' '.phase == "verify" and .strikes == 2'
ok_entry 'new track independent' s1 't:p2' '.phase == "execute" and .strikes == 0'
jq '.tracks["t:p1"].recon_pending = true | .tracks["t:p1"].plan_pending = true' "$COMPAS_STATE_DIR/s1.json" >"$T/scratch/s" && mv "$T/scratch/s" "$COMPAS_STATE_DIR/s1.json"
rc 0 'phase same label clears flags only' bash "$G" phase --session s1 t:p1
ok_entry 'same label keeps phase and strikes' s1 't:p1' '.phase == "verify" and .strikes == 2 and .recon_pending == false and .plan_pending == false'
jq '.tracks["t:p2"].phase = "quarantine"' "$COMPAS_STATE_DIR/s1.json" >"$T/scratch/s" && mv "$T/scratch/s" "$COMPAS_STATE_DIR/s1.json"
cp "$COMPAS_STATE_DIR/s1.json" "$T/scratch/before"
rc 2 'phase refused on quarantined entry' bash "$G" phase --session s1 t:p2
check 'refused phase leaves state unchanged' cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/s1.json"
rc 2 'phase refused on a bad label' bash "$G" phase --session s1 'bad label'
for lab in '.' '..' 'a/b' '' 'x y' 'a,b'; do
  rc 2 "phase label [$lab] rejected" bash "$G" phase --session s9 "$lab"
done
check 'rejected labels create no quarantine dir' test ! -e "$COMPAS_STATE_DIR/quarantine"
check 'rejected labels create no state' test ! -e "$COMPAS_STATE_DIR/s9.json"
rc 0 'phase ... allowed' bash "$G" phase --session s9 '...'
rc 0 'phase a.b allowed' bash "$G" phase --session s9 'a.b'
ok_entry 'dots label entry' s9 '...' '.phase == "execute"'
ok_entry 'a.b label entry' s9 'a.b' '.phase == "execute"'
rc 2 'no session id' env -u CLAUDE_SESSION_ID bash "$G" phase t:p1
rc 2 'no session id for init' env -u CLAUDE_SESSION_ID bash "$G" init
rc 0 'CLAUDE_SESSION_ID env' env CLAUDE_SESSION_ID=s8 bash "$G" init
check 'env session id state' test -f "$COMPAS_STATE_DIR/s8.json"
rc 0 'stdin JSON session id' bash -c "echo '{\"session_id\":\"s7\"}' | bash '$G' init"
check 'stdin session id state' test -f "$COMPAS_STATE_DIR/s7.json"
rc 2 'invalid session id' bash "$G" init --session '../x'
rc 2 'phase --session without value' bash "$G" phase --session
rc 2 'extra argument' bash "$G" phase --session s1 t:p1 t:p2
rc 2 'unknown subcommand' bash "$G" bogus --session s1
rc 2 'no subcommand' bash "$G"

# ---- Existing compas state is validated and never re-imported ----
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
printf '%s' '{"session_id":"s1","repo_tier":"unknown","tracks":{"t:v":{"phase":"grade","explored":true,"planned":true,"executed":true,"strikes":2,"recon_pending":false,"plan_pending":true,"last_fail":{"class":"counted","open":true},"legacy_label":"t:v"},"legacy:default":{"phase":"done","explored":false,"planned":false,"executed":false,"strikes":0,"recon_pending":false,"plan_pending":false,"last_fail":null},"t:w":{"phase":"execute","explored":false,"planned":false,"executed":false,"strikes":1,"recon_pending":false,"plan_pending":false}}}' >"$COMPAS_STATE_DIR/s1.json"
cp "$COMPAS_STATE_DIR/s1.json" "$T/scratch/before"
rc 0 'valid compas state with last_fail accepted' bash "$G" init --session s1
check 'valid state kept byte-identical' cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/s1.json"
seed s1 "$(lgj '{"plan_phase":"t:zz","strikes":2}')"
rc 0 'existing state wins over a legacy file' bash "$G" init --session s1
check 'legacy ignored when compas state exists' cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/s1.json"
for bad in '{"session_id":"s1","repo_tier":"unknown","tracks":{".":{"phase":"execute","explored":false,"planned":false,"executed":false,"strikes":0,"recon_pending":false,"plan_pending":false}}}' \
  '{"session_id":"s1","repo_tier":"unknown","tracks":{"t:b":{"phase":"bogus","explored":false,"planned":false,"executed":false,"strikes":0,"recon_pending":false,"plan_pending":false}}}' \
  '{"session_id":"s1","repo_tier":"unknown","tracks":{"t:b":{"phase":"execute","explored":false,"planned":false,"executed":false,"strikes":0,"recon_pending":false,"plan_pending":false,"last_fail":{"class":"bogus","open":true}}}}' \
  '{"session_id":"s1","repo_tier":"unknown","tracks":{"t:b":{"phase":"execute","explored":false,"planned":false,"executed":false,"strikes":-1,"recon_pending":false,"plan_pending":false}}}' \
  '{"session_id":"s1","repo_tier":"unknown","tracks":{"t:b":{"phase":"execute","explored":false,"planned":false,"executed":false,"strikes":0,"recon_pending":false}}}'; do
  printf '%s' "$bad" >"$COMPAS_STATE_DIR/s1.json"
  rc 2 'bad compas state denied' bash "$G" init --session s1
done

# ---- Legacy migration: keys (Requirement 2, Entry label) ----
mig 'valid label kept' 0 s1 "$(lgj '{"plan_phase":"t:p1","strikes":1,"explored":true,"planned":true,"executed":false,"plan_pending":true}')"
ok_entry 'valid label key' s1 't:p1' '.phase == "execute" and .strikes == 1 and .plan_pending == true and .recon_pending == false and .last_fail == null and (has("legacy_label") | not)'
same_legacy 'valid label legacy values' s1 't:p1'
ok_state 'migrated repo_tier' s1 '.repo_tier == "unknown" and (.tracks | keys == ["t:p1"])'
no_escape 'valid label'
mig 'valid label of 64 chars kept' 0 s1 "$(lgk "\"$(printf 'a%.0s' {1..64})\"")"
ok_entry 'label at the 64-char limit kept' s1 "$(printf 'a%.0s' {1..64})" '.phase == "execute"'
for pp in "$(printf 'a%.0s' {1..65})" '../x y/z' $'t:p\n1' '.' '..'; do
  mig "label [$pp] maps to legacy hex" 0 s1 "$(lgk "$(jq -nc --arg p "$pp" '$p')")"
  key=$(hk "$pp")
  ok_entry "hex key for [$pp]" s1 "$key" '.phase == "execute"'
  n=$((n+1)); jq -e --arg k "$key" --arg lp "$pp" '.tracks[$k].legacy_label == $lp' "$COMPAS_STATE_DIR/s1.json" >/dev/null 2>&1 || fail "legacy_label not kept for [$pp]"
  same_legacy "hex legacy values [$pp]" s1 "$key"
  n=$((n+1)); jq -e '(.tracks | keys | length) == 1' "$COMPAS_STATE_DIR/s1.json" >/dev/null 2>&1 || fail "unexpected keys for [$pp]"
  no_escape "hex label [$pp]" "$pp"
done
for pp in '' 'null' '5' '{}' '[]' 'true'; do
  if [[ -z $pp ]]; then js='""'; else js=$pp; fi
  mig "non-string/empty plan_phase [$js] -> legacy:default" 0 s1 "$(lgk "$js")"
  ok_entry "legacy:default for [$js]" s1 'legacy:default' '.phase == "execute" and (has("legacy_label") | not)'
  same_legacy "default legacy values [$js]" s1 'legacy:default'
done
mig 'absent plan_phase -> legacy:default' 0 s1 "$(lgj '{"strikes":2}')"
ok_entry 'absent plan_phase key' s1 'legacy:default' '.strikes == 2 and (has("legacy_label") | not)'
same_legacy 'absent plan_phase values' s1 'legacy:default'
mig 'strikes 0 imports' 0 s1 "$(lgj '{"plan_phase":"t:s0","strikes":0}')"
ok_entry 'strikes 0 kept' s1 't:s0' '.strikes == 0 and .phase == "execute"'
mig 'strikes 1e9 imports (opus tier)' 0 s1 "$(lgj '{"plan_phase":"t:big","strikes":1e9}')"
ok_entry 'strikes 1e9 kept' s1 't:big' '.strikes == 1000000000 and .phase == "execute" and .last_fail == null'
same_legacy 'strikes 1e9 values' s1 't:big'
mig 'non-quarantined strikes 3 imports as execute' 0 s1 "$(lgj '{"plan_phase":"t:s3","strikes":3}')"
ok_entry 'strikes 3 entry' s1 't:s3' '.phase == "execute" and .strikes == 3 and .last_fail == null'
same_legacy 'strikes 3 values' s1 't:s3'
for pp in true false; do
  mig "plan_pending $pp imports as $pp" 0 s1 "$(lgj "{\"plan_phase\":\"t:pp\",\"plan_pending\":$pp}")"
  ok_entry "plan_pending $pp" s1 't:pp' ".plan_pending == $pp"
  same_legacy "plan_pending $pp values" s1 't:pp'
done
mig 'plan_pending absent imports false' 0 s1 "$(lgj '{"plan_phase":"t:pn"}')"
ok_entry 'plan_pending absent is false' s1 't:pn' '.plan_pending == false'
mig 'recon_pending absent imports as false' 0 s1 "$(lgj '{"plan_phase":"t:rn"}')"
ok_entry 'recon_pending absent is false' s1 't:rn' '.recon_pending == false'

# ---- Legacy repo_tier (spec Requirement 1: copied from the legacy file, "unknown" only when ABSENT) ----
# The importer and the compas state validator are tested against the SAME value matrix: every value the importer
# writes must be accepted by the validator on the next run, and every value the validator rejects must not be imported.
# A present string (normal or empty) is copied verbatim. A present non-string (number, object, array, boolean, null)
# would make the copied state fail the validator (which requires a string), so it is NOT importable: one stderr note,
# no compas state, legacy file untouched; it is never silently rewritten to "unknown". [spec conflict: see plan.md]
for rt in '"sonnet"' '""'; do
  mig "repo_tier [$rt] copied verbatim" 0 s1 "$(lgj "{\"plan_phase\":\"t:rt\",\"repo_tier\":$rt}")"
  ok_state "repo_tier [$rt] preserved" s1 ".repo_tier == $rt"
  same_legacy "repo_tier [$rt] entry values" s1 't:rt'
  cp "$COMPAS_STATE_DIR/s1.json" "$T/scratch/before"
  rc 0 "repo_tier [$rt] imported state passes the validator" bash "$G" init --session s1
  check "repo_tier [$rt] revalidated state unchanged" cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/s1.json"
done
mig 'repo_tier absent defaults to unknown' 0 s1 "$(lgj '{"plan_phase":"t:rt"}' | jq -c 'del(.repo_tier)')"
ok_state 'repo_tier absent -> unknown' s1 '.repo_tier == "unknown"'
rc 0 'repo_tier absent imported state passes the validator' bash "$G" init --session s1
for rt in '5' '{}' '[]' 'true' 'false' 'null'; do
  nonimp "repo_tier [$rt] present non-string" "$(lgj "{\"plan_phase\":\"t:rt\",\"repo_tier\":$rt}")"
  # Same value in an existing compas state: the validator rejects it (exit 2), file left as is.
  reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
  jq -nc --argjson rt "$rt" '{session_id:"s1",repo_tier:$rt,tracks:{}}' >"$COMPAS_STATE_DIR/s1.json"
  cp "$COMPAS_STATE_DIR/s1.json" "$T/scratch/before"
  rc 2 "repo_tier [$rt] rejected by the compas state validator" bash "$G" init --session s1
  check "repo_tier [$rt] rejected state unchanged" cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/s1.json"
done
for rt in '"sonnet"' '""'; do
  reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
  jq -nc --argjson rt "$rt" '{session_id:"s1",repo_tier:$rt,tracks:{}}' >"$COMPAS_STATE_DIR/s1.json"
  rc 0 "repo_tier [$rt] accepted by the compas state validator" bash "$G" init --session s1
done

# ---- Quarantined legacy states and markers (Requirement 2, Requirement 5 writing) ----
mig 'quarantined valid label keeps key and writes marker' 0 s1 "$(lgj '{"plan_phase":"t:q","phase":"quarantine","strikes":3}')"
ok_entry 'quarantined valid key' s1 't:q' '.phase == "quarantine" and .strikes == 3'
same_legacy 'quarantined valid values' s1 't:q'
check 'quarantined valid marker exists' test -f "$COMPAS_STATE_DIR/quarantine/t:q.json"
check 'quarantined valid marker label' jq -e '.label == "t:q"' "$COMPAS_STATE_DIR/quarantine/t:q.json"
mig 'quarantined out-of-range label maps to hex' 0 s1 "$(lgj "{\"plan_phase\":$(jq -nc --arg p '../x y/z' '$p'),\"phase\":\"quarantine\",\"strikes\":3}")"
key=$(hk '../x y/z')
ok_entry 'quarantined hex key' s1 "$key" '.phase == "quarantine" and .strikes == 3 and .legacy_label == "../x y/z"'
check 'quarantined hex marker exists' test -f "$COMPAS_STATE_DIR/quarantine/$key.json"
no_escape 'quarantined hex label' '../x y/z'
mig 'marker precedence: existing marker keeps the marker and imports quarantine' 0 s1 "$(lgj '{"plan_phase":"t:m","strikes":2,"explored":true,"plan_pending":true}')"
reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:m","strikes":2,"explored":true,"plan_pending":true}')"
mkdir -p "$COMPAS_STATE_DIR/quarantine"; printf '{"orig":true}' >"$COMPAS_STATE_DIR/quarantine/t:m.json"
cp "$COMPAS_STATE_DIR/quarantine/t:m.json" "$T/scratch/marker.copy"
rc 0 'marker precedence init' bash "$G" init --session s1
ok_entry 'marker precedence phase' s1 't:m' '.phase == "quarantine"'
same_legacy 'marker precedence keeps strikes and flags' s1 't:m' nophase
check 'existing marker not rewritten' cmp -s "$T/scratch/marker.copy" "$COMPAS_STATE_DIR/quarantine/t:m.json"
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"; : >"$COMPAS_STATE_DIR/quarantine"
seed s1 "$(lgj '{"plan_phase":"t:u","phase":"quarantine","strikes":3}')"
rc 2 'unwritable quarantine dir denies' bash "$G" init --session s1
check 'unwritable: no compas state written' test ! -e "$COMPAS_STATE_DIR/s1.json"
legacy_same 'unwritable quarantine' s1

# Migrated quarantine marker repo_root is the canonical cwd Git root (spec Requirement 5, Marker), not null.
reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:q","phase":"quarantine","strikes":3}')"
RR=$T/scratch/repo; mkdir -p "$RR/sub"; git -C "$RR" init -q 2>/dev/null; RRC=$(cd -P "$RR" && pwd -P)
n=$((n+1)); (cd "$RR/sub" && bash "$G" init --session s1 >/dev/null 2>&1) || fail 'migration from a repo subdir'
n=$((n+1)); jq -e --arg r "$RRC" '.repo_root == $r and .label == "t:q" and .session_id == "s1"' "$COMPAS_STATE_DIR/quarantine/t:q.json" >/dev/null 2>&1 || fail "marker repo_root not the cwd git root $RRC: $(cat "$COMPAS_STATE_DIR/quarantine/t:q.json")"
reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:q","phase":"quarantine","strikes":3}')"
n=$((n+1)); (cd "$T/scratch" && bash "$G" init --session s1 >/dev/null 2>&1) || fail 'migration outside a git repo'
n=$((n+1)); jq -e --arg r "$(cd -P "$T/scratch" && pwd -P)" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:q.json" >/dev/null 2>&1 || fail 'marker repo_root outside git is not the cwd'
reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:q","phase":"quarantine","strikes":3}')"
n=$((n+1)); echo "{\"session_id\":\"s1\",\"cwd\":\"$RR/sub\"}" | bash "$G" init >/dev/null 2>&1 || fail 'migration with payload cwd'
n=$((n+1)); jq -e --arg r "$RRC" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:q.json" >/dev/null 2>&1 || fail 'marker repo_root from payload cwd'
# Re-gate 8 (spec Requirement 8): a nonempty cwd is kept verbatim, so an existing directory whose name ends in a newline, CR
# or tab is the marker repo_root with those bytes intact. $PWD is used only for an absent or empty cwd. The expected value is
# the resolved directory name, with exactly one newline terminator (from realpath) removed.
for ch in $'\n' $'\r' $'\t'; do
  nd=$T/scratch/cwdnl/dir$ch; mkdir -p "$nd"
  nex=$(realpath -e -- "$nd" && printf x); nex=${nex%x}; nex=${nex%$'\n'}
  reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:nl","phase":"quarantine","strikes":3}')"
  n=$((n+1)); jq -nc --arg c "$nd" '{session_id:"s1", cwd:$c}' | bash "$G" init >/dev/null 2>&1 || fail "verbatim cwd ending in [${ch@Q}]: init rc"
  n=$((n+1)); jq -e --arg r "$nex" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:nl.json" >/dev/null 2>&1 || fail "verbatim cwd ending in [${ch@Q}]: repo_root is not the name bytes ($(jq -c . "$COMPAS_STATE_DIR/quarantine/t:nl.json" 2>/dev/null))"
  reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:nl","phase":"quarantine","strikes":3}')"
  n=$((n+1)); (cd "$RR/sub" && jq -nc --arg c "$nd" '{session_id:"s1", cwd:$c}' | bash "$G" init >/dev/null 2>&1) || fail "verbatim cwd ending in [${ch@Q}] from another dir: rc"
  n=$((n+1)); jq -e --arg r "$nex" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:nl.json" >/dev/null 2>&1 || fail "verbatim cwd ending in [${ch@Q}] from another dir: repo_root is not the payload cwd"
done
# Absent and empty cwd fall back to $PWD (the git root of the working directory).
reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:nl","phase":"quarantine","strikes":3}')"
n=$((n+1)); (cd "$RR/sub" && echo '{"session_id":"s1","cwd":""}' | bash "$G" init >/dev/null 2>&1) || fail 'empty cwd: init rc'
n=$((n+1)); jq -e --arg r "$RRC" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:nl.json" >/dev/null 2>&1 || fail 'empty cwd: repo_root is not the $PWD git root'
reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:nl","phase":"quarantine","strikes":3}')"
n=$((n+1)); (cd "$RR/sub" && echo '{"session_id":"s1"}' | bash "$G" init >/dev/null 2>&1) || fail 'absent cwd: init rc'
n=$((n+1)); jq -e --arg r "$RRC" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:nl.json" >/dev/null 2>&1 || fail 'absent cwd: repo_root is not the $PWD git root'

# Lock order and concurrency (spec Requirement 5, Locking): migration takes the session lock, then the label lock, and
# checks the existing marker under the label lock, so a concurrent reset cannot remove the marker mid-import.
# Synchronisation is event-driven, never a fixed sleep: the holder signals over a FIFO that it holds the label lock and
# then blocks on a second FIFO until released (no holder timeout races the test; a 300 s safety bound is recorded and
# asserted). The test then polls (bounded, 30 s) until init is observed BLOCKED in flock(1) on the label lock file.
LLK=$(realpath -m -- "$COMPAS_STATE_DIR/quarantine/t:m.lock")
lockrun() { # MODE: holder takes the label lock for t:m; on release, MODE=reset removes the marker (a concurrent reset)
  local mode=$1 p _
  reset_dirs; seed s1 "$(lgj '{"plan_phase":"t:m","strikes":2,"explored":true}')"
  mkdir -p "$COMPAS_STATE_DIR/quarantine"; printf '{"orig":true}' >"$COMPAS_STATE_DIR/quarantine/t:m.json"
  rm -f "$T/scratch/ready" "$T/scratch/rel" "$T/scratch/holder-timeout"; mkfifo "$T/scratch/ready" "$T/scratch/rel"
  exec {readyfd}<>"$T/scratch/ready" {relfd}<>"$T/scratch/rel" # read-write opens never block on Linux
  ( flock -x 8; echo held >&"$readyfd"
    read -r -t 300 -u "$relfd" _ || : >"$T/scratch/holder-timeout"
    [[ $mode == reset ]] && rm -f "$COMPAS_STATE_DIR/quarantine/t:m.json"; : ) 8>"$COMPAS_STATE_DIR/quarantine/t:m.lock" &
  holder=$!
  n=$((n+1)); read -r -t 30 -u "$readyfd" _ || fail "lockrun $mode: holder never signalled that it holds the label lock"
  bash "$G" init --session s1 >/dev/null 2>&1 &
  initp=$!
  blocked=
  for _ in $(seq 3000); do # bounded poll: init's flock child holding fd 8 on the label lock file means it waits there
    for p in $(pgrep -P "$initp" -x flock); do
      [[ $(readlink "/proc/$p/fd/8" 2>/dev/null) == "$LLK" ]] && blocked=1
    done
    [[ -n $blocked ]] && break
    kill -0 "$initp" 2>/dev/null || break
    sleep 0.01
  done
  n=$((n+1)); [[ -n $blocked ]] || fail "lockrun $mode: migration never observed blocked in flock on the label lock"
}
lockrel() { # MODE: release the holder, wait for both; init must exit 0 and the holder must not have hit its safety bound
  local mode=$1 irc
  echo go >&"$relfd"; wait "$holder"; wait "$initp"; irc=$?
  exec {readyfd}<&- {relfd}<&-
  n=$((n+1)); [[ $irc == 0 ]] || fail "lockrun $mode: blocked migration failed rc=$irc"
  check "lockrun $mode: holder released by the test, not by its safety bound" test ! -e "$T/scratch/holder-timeout"
}
lockrun reset
n=$((n+1)); kill -0 "$initp" 2>/dev/null || fail 'migration did not block on the held label lock'
check 'migration blocked: no state saved yet' test ! -e "$COMPAS_STATE_DIR/s1.json"
n=$((n+1)); flock -n "$COMPAS_STATE_DIR/s1.lock" true 2>/dev/null && fail 'session lock not held while waiting for the label lock (lock order)'
lockrel reset
ok_entry 'marker removed by a concurrent reset is not imported as quarantine' s1 't:m' '.phase == "execute" and .strikes == 2 and .explored == true'
lockrun keep
lockrel keep
ok_entry 'marker kept under the lock is imported as quarantine' s1 't:m' '.phase == "quarantine" and .strikes == 2'
check 'kept marker unchanged' test "$(cat "$COMPAS_STATE_DIR/quarantine/t:m.json")" = '{"orig":true}'

# ---- Non-importable legacy shapes (Requirement 2, importability) ----
nonimp 'unparseable JSON' '{"phase":'
nonimp 'non-object' '[1,2]'
nonimp 'unknown phase' "$(lgj '{"phase":"bogus"}')"
nonimp 'missing phase' "$(lgj '{}' | jq -c 'del(.phase)')"
nonimp 'missing strikes' "$(lgj '{}' | jq -c 'del(.strikes)')"
nonimp 'non-numeric strikes' "$(lgj '{"strikes":"1"}')"
nonimp 'null strikes' "$(lgj '{"strikes":null}')"
nonimp 'negative strikes' "$(lgj '{"strikes":-1}')"
nonimp 'fractional strikes' "$(lgj '{"strikes":0.5}')"
nonimp 'recon_pending as string' "$(lgj '{"recon_pending":"yes"}')"
nonimp 'recon_pending as number' "$(lgj '{"recon_pending":1}')"
nonimp 'plan_pending as null' "$(lgj '{"plan_pending":null}')"
nonimp 'legacy with a tracks key' "$(lgj '{"tracks":{}}')"

# ---- Transcript-label reader (spec Definitions, Transcript label and Hardened transcript reader) ----
rec $'TRACK: t:p1\nbody' >"$TR/ok.jsonl"
tlcase 'valid first line' 't:p1' "$TR/ok.jsonl"
rec $'TRACK: t:p1\r\nbody' >"$TR/cr.jsonl"; tlcase 'trailing CR stripped' 't:p1' "$TR/cr.jsonl"
rec $'\n  \n\nTRACK: t:p1' >"$TR/blank.jsonl"; tlcase 'leading blank lines skipped' 't:p1' "$TR/blank.jsonl"
rec $'hello\nTRACK: t:p1' >"$TR/late.jsonl"; tlcase 'marker not on first non-blank line' '' "$TR/late.jsonl"
rec ' TRACK: t:p1' >"$TR/indent.jsonl"; tlcase 'indented marker is not exact' '' "$TR/indent.jsonl"
rec 'TRACK: t:p1 ' >"$TR/trail.jsonl"; tlcase 'trailing space is not exact' '' "$TR/trail.jsonl"
rec 'TRACK: a/b' >"$TR/slash.jsonl"; tlcase 'bad label a/b' '' "$TR/slash.jsonl"
rec 'TRACK: .' >"$TR/dot.jsonl"; tlcase 'label . rejected' '' "$TR/dot.jsonl"
rec 'TRACK: ..' >"$TR/dotdot.jsonl"; tlcase 'label .. rejected' '' "$TR/dotdot.jsonl"
rec 'TRACK: ' >"$TR/empty.jsonl"; tlcase 'empty label rejected' '' "$TR/empty.jsonl"
rec 'TRACK: ...' >"$TR/dots3.jsonl"; tlcase 'label ... allowed' '...' "$TR/dots3.jsonl"
rec 'TRACK: a.b' >"$TR/ab.jsonl"; tlcase 'label a.b allowed' 'a.b' "$TR/ab.jsonl"
printf '%s\n' '{"type":"assistant","message":{"role":"assistant","content":"TRACK: t:p1"}}' >"$TR/asst.jsonl"
tlcase 'no user message' '' "$TR/asst.jsonl"
printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"TRACK: t:p2"}]}}' >"$TR/block.jsonl"
tlcase 'text block content' 't:p2' "$TR/block.jsonl"
printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"TRACK"},{"type":"text","text":": t:p3"}]}}' >"$TR/split.jsonl"
tlcase 'text blocks concatenated' 't:p3' "$TR/split.jsonl"
printf '%s\n' '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","text":"TRACK: t:x"},{"type":"text","text":"TRACK: t:p4"}]}}' >"$TR/nontext.jsonl"
tlcase 'non-text blocks ignored' 't:p4' "$TR/nontext.jsonl"
{ rec 'hello'; rec 'TRACK: t:p1'; } >"$TR/first.jsonl"; tlcase 'only the first user record counts' '' "$TR/first.jsonl"
printf '%s\n' '{"type":"user","message":{"content":"TRACK: t:p5"}}' >"$TR/typeonly.jsonl"; tlcase 'type user without role' 't:p5' "$TR/typeonly.jsonl"
printf '%s\n' '{"message":{"role":"user","content":"TRACK: t:p6"}}' >"$TR/roleonly.jsonl"; tlcase 'role user without type' 't:p6' "$TR/roleonly.jsonl"
{ printf '%s\n' 'not json at all'; rec 'TRACK: t:p1'; } >"$TR/junk.jsonl"; tlcase 'unparseable line before the user record' 't:p1' "$TR/junk.jsonl"
printf '%s\n' '{"type":"user","message":{"role":"user","content":42}}' >"$TR/num.jsonl"; tlcase 'non-string non-array content' '' "$TR/num.jsonl"
tlcase 'relative path' '' 'projects/tr/ok.jsonl'
tlcase 'empty path' '' ''
tlcase 'dot-dot segment' '' "$TR/../tr/ok.jsonl"
tlcase 'dot segment' '' "$TR/./ok.jsonl"
cp "$TR/ok.jsonl" "$TR/nl"$'\n'".jsonl"; tlcase 'newline in path' '' "$TR/nl"$'\n'".jsonl"
cp "$TR/ok.jsonl" "$TR/cr"$'\r'".jsonl"; tlcase 'CR in path' '' "$TR/cr"$'\r'".jsonl"
cp "$TR/ok.jsonl" "$T/outside/ok.jsonl"; tlcase 'outside the root' '' "$T/outside/ok.jsonl"
ln -s "$T/outside/ok.jsonl" "$TR/link.jsonl"; tlcase 'symlink out of the root' '' "$TR/link.jsonl"
mkfifo "$TR/fifo.jsonl"; tlcase 'FIFO is never opened' '' "$TR/fifo.jsonl"
mkdir "$TR/dir.jsonl"; tlcase 'non-regular file' '' "$TR/dir.jsonl"
tlcase 'missing file' '' "$TR/missing.jsonl"
n=$((n+1)); got=$(ROUTER_TRANSCRIPT_ROOT=$T/projects$'\n' timeout 10 bash "$G" transcript-label "$TR/ok.jsonl" 2>/dev/null); [[ -z $got ]] || fail "root with a newline accepted: $got"
n=$((n+1)); got=$(ROUTER_TRANSCRIPT_ROOT=$T/projects$'\r' timeout 10 bash "$G" transcript-label "$TR/ok.jsonl" 2>/dev/null); [[ -z $got ]] || fail "root with a CR accepted: $got"
{ yes '{"type":"assistant","message":{"role":"assistant","content":"pad"}}' | head -c 1100000; echo; rec 'TRACK: t:p1'; } >"$TR/big-late.jsonl"
tlcase 'marker beyond 1 MiB is unresolved' '' "$TR/big-late.jsonl"
{ rec 'TRACK: t:p1'; yes '{"type":"assistant","message":{"role":"assistant","content":"pad"}}' | head -c 1100000; echo; } >"$TR/big-early.jsonl"
tlcase 'marker within the first 1 MiB resolves' 't:p1' "$TR/big-early.jsonl"

# NUL cannot be passed in argv but can arrive inside a JSON payload on stdin (a \u0000 escape): it is rejected, never stripped.
plcase() { # NAME EXPECTED JSON_PAYLOAD
  local got rc_got
  got=$(printf '%s' "$3" | timeout 10 bash "$G" transcript-label --payload 2>/dev/null); rc_got=$?
  n=$((n+1)); [[ $rc_got == 0 && $got == "$2" ]] || fail "payload reader $1: want='$2' got='$got' rc=$rc_got"
}
plcase 'payload path resolves' 't:p1' "$(jq -nc --arg p "$TR/ok.jsonl" '{transcript_path:$p}')"
plcase 'NUL at the end of the path' '' "$(printf '{"transcript_path":"%s\\u0000"}' "$TR/ok.jsonl")"
plcase 'NUL in the middle of the path' '' "$(printf '{"transcript_path":"%s\\u0000.bak"}' "$TR/ok.jsonl")"
plcase 'NUL before the file name' '' "$(printf '{"transcript_path":"%s\\u0000/ok.jsonl"}' "$TR")"
plcase 'newline at the end of the path' '' "$(jq -nc --arg p "$TR/ok.jsonl"$'\n' '{transcript_path:$p}')"
plcase 'non-string path' '' '{"transcript_path":5}'
plcase 'absent path' '' '{}'
plcase 'unparseable payload' '' '{"transcript_path":'
# NUL in the root: ROUTER_TRANSCRIPT_ROOT is an environment variable, which cannot carry a NUL, so only newline and CR roots are expressible (above).

# ---- handback_verdict reuse: the shared helper reproduces router.sh handback_verdict for the same inputs ----
RH=$(dirname "$G")/router.sh
eval "$(sed -n '/^handback_verdict() {/,/^}/p' "$RH")"
hb() { jq -nc --arg m "$1" '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:$m}}]}}'; }
hvcase() { # NAME PATH: compas handback-verdict output equals router.sh handback_verdict output (and EXPECTED if given)
  local want got
  want=$(handback_verdict "$2" 2>/dev/null); got=$(timeout 10 bash "$G" handback-verdict "$2" 2>/dev/null)
  n=$((n+1)); [[ $got == "$want" && ( -z ${3+x} || $got == "$3" ) ]] || fail "handback_verdict reuse $1: router='$want' compas='$got' expected='${3-?}'"
}
hb $'report\nVERDICT: PASS' >"$TR/h-pass.jsonl"; hvcase 'PASS' "$TR/h-pass.jsonl" PASS
hb $'report\nVERDICT: FAIL\n' >"$TR/h-fail.jsonl"; hvcase 'FAIL trailing blank' "$TR/h-fail.jsonl" FAIL
hb $'VERDICT: PASS\r' >"$TR/h-cr.jsonl"; hvcase 'CR stripped' "$TR/h-cr.jsonl" PASS
hb $'VERDICT: PASS\nmore' >"$TR/h-notlast.jsonl"; hvcase 'verdict not last line' "$TR/h-notlast.jsonl" ''
{ hb 'VERDICT: PASS'; hb 'VERDICT: FAIL'; } >"$TR/h-last.jsonl"; hvcase 'last handback wins' "$TR/h-last.jsonl" FAIL
{ hb 'VERDICT: PASS'; echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"SubagentHandback","input":{"message":5}}]}}'; } >"$TR/h-nonstr.jsonl"; hvcase 'last handback non-string' "$TR/h-nonstr.jsonl" ''
rec 'VERDICT: PASS' >"$TR/h-user.jsonl"; hvcase 'user record is not a handback' "$TR/h-user.jsonl" ''
{ yes '{"type":"user","message":{"role":"user","content":"pad"}}' | head -c 1100000; echo; hb 'VERDICT: PASS'; } >"$TR/h-big.jsonl"; hvcase 'verdict in the last 1 MiB' "$TR/h-big.jsonl" PASS
{ hb 'VERDICT: FAIL'; yes '{"type":"user","message":{"role":"user","content":"pad"}}' | head -c 1100000; echo; } >"$TR/h-early.jsonl"; hvcase 'verdict beyond the last 1 MiB' "$TR/h-early.jsonl" ''
hvcase 'relative path' 'projects/tr/h-pass.jsonl' ''
hvcase 'dot-dot segment' "$TR/../tr/h-pass.jsonl" ''
hvcase 'outside the root' "$T/outside/ok.jsonl" ''
cp "$TR/h-pass.jsonl" "$T/outside/h.jsonl"; ln -s "$T/outside/h.jsonl" "$TR/h-link.jsonl"; hvcase 'symlink out of the root' "$TR/h-link.jsonl" ''
hvcase 'FIFO' "$TR/fifo.jsonl" ''
hvcase 'missing file' "$TR/missing.jsonl" ''
cp "$TR/h-pass.jsonl" "$TR/hnl"$'\n'".jsonl"; hvcase 'newline in path' "$TR/hnl"$'\n'".jsonl" ''

# ---- Hook entry points (spec Requirement 8; Phase 3 tests): dispatch gating, stop correlation, Teacher verdicts ----
# Synthetic payloads on stdin, driven through the hook subcommands. hook NAME RC SUB PAYLOAD [MSG...]: the exit code is RC,
# stdout is empty, stderr has at most one line, and each MSG appears in stderr (a denial is named by its message, not rc alone).
hook() {
  local name=$1 exp=$2 sub=$3 pl=$4 got m
  shift 4
  printf '%s' "$pl" | bash "$G" "$sub" >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
  n=$((n+1)); [[ $got == "$exp" ]] || fail "$name expected rc=$exp got=$got: $(cat "$T/scratch/err")"
  n=$((n+1)); ! grep -q 'usage:' "$T/scratch/err" || fail "$name: entry point '$sub' not implemented (usage message)"
  n=$((n+1)); [[ ! -s $T/scratch/out ]] || fail "$name: stdout not empty"
  n=$((n+1)); [[ $(grep -c . "$T/scratch/err") -le 1 ]] || fail "$name: more than one stderr line: $(cat "$T/scratch/err")"
  for m in "$@"; do n=$((n+1)); grep -qF -- "$m" "$T/scratch/err" || fail "$name: stderr lacks [$m]: $(cat "$T/scratch/err")"; done
  return 0
}
# E PHASE STRIKES [EXTRA_JSON]: one per-track entry (flags false, last_fail null unless EXTRA_JSON overrides them).
E() { jq -nc --arg p "$1" --argjson s "$2" --argjson x "${3-null}" '{phase:$p,explored:false,planned:false,executed:false,strikes:$s,recon_pending:false,plan_pending:false,last_fail:null} + ($x // {})'; }
# cstate SID TRACKS_JSON: writes a valid compas state file for SID.
cstate() { mkdir -p "$COMPAS_STATE_DIR"; jq -nc --arg s "$1" --argjson t "$2" '{session_id:$s,repo_tier:"unknown",tracks:$t}' >"$COMPAS_STATE_DIR/$1.json"; }
# patch SID JQ_FILTER: edits the compas state of SID in place.
patch() { jq "$2" "$COMPAS_STATE_DIR/$1.json" >"$T/scratch/p" && mv -f -- "$T/scratch/p" "$COMPAS_STATE_DIR/$1.json"; }
# keep / same: snapshot the s1 state, then assert it is unchanged (canonical JSON, so a rewrite with equal content passes).
keep() { cp -- "$COMPAS_STATE_DIR/s1.json" "$T/scratch/before"; }
same() { n=$((n+1)); diff -q <(jq -S . "$T/scratch/before") <(jq -S . "$COMPAS_STATE_DIR/s1.json") >/dev/null 2>&1 || fail "$1: state changed"; }
# gate_seed: session s1 with one entry per phase; execute entries at every ladder tier (t:a 0 haiku, t:b 1 sonnet,
# t:c 2 opus) and t:k at strikes 3 (quarantine at its next dispatch).
gate_seed() {
  reset_dirs
  cstate s1 "$(jq -nc --argjson a "$(E execute 0)" --argjson b "$(E execute 1)" --argjson c "$(E execute 2)" \
    --argjson k "$(E execute 3)" --argjson v "$(E verify 0)" --argjson e "$(E explore 0)" --argjson p "$(E plan 0)" \
    --argjson g "$(E grade 0)" --argjson d "$(E done 0)" --argjson q "$(E quarantine 0)" \
    '{"t:a":$a,"t:b":$b,"t:c":$c,"t:k":$k,"t:v":$v,"t:e":$e,"t:p":$p,"t:g":$g,"t:d":$d,"t:q":$q}')"
}
# seed_vt: t:a in grade (strikes 0) and t:b in execute (strikes 1, the other track that must never change).
seed_vt() { cstate s1 "$(jq -nc --argjson a "$(E grade 0)" --argjson b "$(E execute 1)" '{"t:a":$a,"t:b":$b}')"; }
# P LABEL: a dispatch prompt whose first non-blank line is the track marker.
P() { printf 'TRACK: %s\nbody' "$1"; }
# mainagent TYPE MODEL PROMPT: main-thread Agent call (no agent_id).
mainagent() { jq -nc --arg t "$1" --arg m "$2" --arg p "$3" --arg c "$T/scratch" \
  '{session_id:"s1",cwd:$c,tool_name:"Agent",tool_input:{subagent_type:$t,model:$m,prompt:$p}}'; }
# childagent TYPE MODEL PROMPT TRANSCRIPT: child Agent call; TRANSCRIPT "-" omits transcript_path.
childagent() { jq -nc --arg t "$1" --arg m "$2" --arg p "$3" --arg tp "$4" --arg c "$T/scratch" \
  '{session_id:"s1",cwd:$c,agent_id:"c1",tool_name:"Agent",tool_input:{subagent_type:$t,model:$m,prompt:$p}} + (if $tp == "-" then {} else {transcript_path:$tp} end)'; }
# stp TYPE MESSAGE TRANSCRIPT: SubagentStop payload; TRANSCRIPT "-" omits agent_transcript_path.
stp() { jq -nc --arg t "$1" --arg m "$2" --arg p "$3" --arg c "$T/scratch" \
  '{session_id:"s1",cwd:$c,agent_type:$t,last_assistant_message:$m} + (if $p == "-" then {} else {agent_transcript_path:$p} end)'; }
# LT SUFFIX: transcript fixture whose first user record is TRACK: t:SUFFIX (L-zz unknown to any state, L-none has no marker).
for x in a b c d e g k p q v; do rec "TRACK: t:$x" >"$TR/L-$x.jsonl"; done
rec 'TRACK: t:zz' >"$TR/L-zz.jsonl"; rec 'TRACK: .' >"$TR/L-dot.jsonl"; rec 'no marker here' >"$TR/L-none.jsonl"
LT() { printf '%s/L-%s.jsonl' "$TR" "$1"; }

# ---- Dispatch gating, main thread (spec Requirement 3): marker, per-entry phase rule and ladder ----
gate_seed
hook 'main: missing TRACK marker denied' 2 pretool "$(mainagent logic haiku 'no marker')" 'TRACK:' 't:a'
hook 'main: marker not the first non-blank line denied' 2 pretool "$(mainagent logic haiku $'hello\nTRACK: t:a')" 'TRACK:' 't:a'
hook 'main: PERSONA line before the marker denied' 2 pretool "$(mainagent logic haiku $'PERSONA: x\nTRACK: t:a')" 'TRACK:' 't:a'
hook 'main: marker with two spaces after the colon denied' 2 pretool "$(mainagent logic haiku $'TRACK:  t:a\nbody')" 'TRACK:' 't:a'
hook 'main: label a/b denied' 2 pretool "$(mainagent logic haiku $'TRACK: a/b\nbody')" 'TRACK:' 't:a'
hook 'main: label . denied' 2 pretool "$(mainagent logic haiku $'TRACK: .\nbody')" 'TRACK:' 't:a'
hook 'main: label .. denied' 2 pretool "$(mainagent logic haiku $'TRACK: ..\nbody')" 'TRACK:' 't:a'
hook 'main: unknown label denied and known labels named' 2 pretool "$(mainagent logic haiku $'TRACK: t:zz\nbody')" 'TRACK:' 't:a'
hook 'main: PERSONA line after the marker allowed' 0 pretool "$(mainagent logic haiku $'TRACK: t:a\nPERSONA: x\nbody')"
hook 'main: trailing CR on the marker line allowed' 0 pretool "$(mainagent logic haiku $'TRACK: t:a\r\nbody')"
hook 'main: empty agent_id is the main thread' 0 pretool "$(mainagent logic haiku "$(P t:a)" | jq -c '.agent_id = ""')"
hook 'main: t:a haiku at strikes 0 allowed' 0 pretool "$(mainagent logic haiku "$(P t:a)")"
hook 'main: t:a sonnet above strikes 0 denied' 2 pretool "$(mainagent logic sonnet "$(P t:a)")"
hook 'main: claude type at the ladder tier denied' 2 pretool "$(mainagent claude haiku "$(P t:a)")"
hook 'main: general-purpose type at the ladder tier denied' 2 pretool "$(mainagent general-purpose haiku "$(P t:a)")"
hook 'main: t:b sonnet at strikes 1 allowed' 0 pretool "$(mainagent logic sonnet "$(P t:b)")"
hook 'main: t:b haiku below strikes 1 denied' 2 pretool "$(mainagent logic haiku "$(P t:b)")"
hook 'main: t:b opus above strikes 1 denied' 2 pretool "$(mainagent logic opus "$(P t:b)")"
hook 'main: t:c opus at strikes 2 allowed' 0 pretool "$(mainagent logic opus "$(P t:c)")"
hook 'main: t:c sonnet below strikes 2 denied' 2 pretool "$(mainagent logic sonnet "$(P t:c)")"
hook 'main: verify entry takes Explore haiku' 0 pretool "$(mainagent Explore haiku "$(P t:v)")"
hook 'main: verify entry denies a Student' 2 pretool "$(mainagent logic haiku "$(P t:v)")"
hook 'main: explore entry takes Explore haiku' 0 pretool "$(mainagent Explore haiku "$(P t:e)")"
hook 'main: explore entry denies Plan' 2 pretool "$(mainagent Plan opus "$(P t:e)")"
hook 'main: plan entry denies Plan opus (Plan is retired)' 2 pretool "$(mainagent Plan opus "$(P t:p)")" 'Agent(Plan) is retired'
for l in e p a v g d; do hook "main: Plan retired in $l (any model)" 2 pretool "$(mainagent Plan opus "$(P t:$l)")" 'Agent(Plan) is retired'; done
hook 'main: Plan retired in quarantine too' 2 pretool "$(mainagent Plan haiku "$(P t:q)")" 'Agent(Plan) is retired'
hook 'main: plan entry denies Explore' 2 pretool "$(mainagent Explore haiku "$(P t:p)")"
hook 'main: execute entry denies Explore' 2 pretool "$(mainagent Explore haiku "$(P t:a)")"
hook 'main: grade entry takes READ-ONLY Teacher' 0 pretool "$(mainagent action '' $'TRACK: t:g\nREAD-ONLY review')"
hook 'main: grade Teacher without READ-ONLY denied' 2 pretool "$(mainagent action '' "$(P t:g)")"
hook 'main: grade Teacher with --write denied' 2 pretool "$(mainagent action '' $'TRACK: t:g\nREAD-ONLY --write')"
hook 'main: grade Teacher with --background denied' 2 pretool "$(mainagent action '' $'TRACK: t:g\nREAD-ONLY --background')"
hook 'main: grade entry denies a Student' 2 pretool "$(mainagent logic haiku "$(P t:g)")"
hook 'main: quarantine entry denies every dispatch' 2 pretool "$(mainagent logic haiku "$(P t:q)")"
hook 'main: strikes 3 is quarantined at its dispatch' 2 pretool "$(mainagent logic opus "$(P t:k)")"
ok_entry 'strikes 3 entry is now quarantine' s1 't:k' '.phase == "quarantine"'
hook 'main: quarantined label stays denied' 2 pretool "$(mainagent logic opus "$(P t:k)")"
hook 'main: other tracks unaffected by one quarantine' 0 pretool "$(mainagent logic haiku "$(P t:a)")"
hook 'main: done entry restarts through Explore haiku' 0 pretool "$(mainagent Explore haiku "$(P t:d)")"
ok_entry 'done entry restarted into explore' s1 't:d' '.phase == "explore"'
# ---- Phase 1 (i38) new cases: main-thread auto-register at explore, Teacher at explore, refused-dispatch next note ----
cstate s1 "$(jq -nc --argjson a "$(E explore 0)" '{"t:a":$a}')"
hook 'N1: main new label t:new at explore takes Explore haiku' 0 pretool "$(mainagent Explore haiku "$(P t:new)")"
ok_entry 'N1: t:new registered at explore' s1 't:new' '.phase == "explore"'
cstate s1 "$(jq -nc --argjson a "$(E explore 0)" '{"t:a":$a}')"
hook 'N2: Teacher on t:a at explore with READ-ONLY allowed' 0 pretool "$(mainagent action '' $'TRACK: t:a\nREAD-ONLY review')"
ok_entry 'N2: t:a unchanged at explore' s1 't:a' '.phase == "explore"'
cstate s1 "$(jq -nc --argjson a "$(E explore 0)" '{"t:a":$a}')"
hook 'N3: Teacher on new label t:new at explore with READ-ONLY allowed' 0 pretool "$(mainagent action '' $'TRACK: t:new\nREAD-ONLY review')"
ok_entry 'N3: t:new registered at explore' s1 't:new' '.phase == "explore"'
cstate s1 "$(jq -nc --argjson a "$(E explore 0)" '{"t:a":$a}')"
hook 'N4: Teacher on t:a at explore without READ-ONLY denied' 2 pretool "$(mainagent action '' "$(P t:a)")" 'TRACK: t:a' 'dispatch refused'
hook 'N4: Teacher on t:a at explore with --write denied' 2 pretool "$(mainagent action '' $'TRACK: t:a\nREAD-ONLY --write')" 'TRACK: t:a' 'dispatch refused'
cstate s1 "$(jq -nc --argjson e "$(E explore 0)" '{"t:e":$e}')"
hook 'N5: refused main dispatch names next step' 2 pretool "$(mainagent general-purpose haiku "$(P t:e)")" 'dispatch refused' 'next: '
gate_seed
hook 'main: done entry denies a Student' 2 pretool "$(mainagent logic haiku "$(P t:d)")"

# ---- Feelings recon and Teacher plan-lock (F1, A1): feelings is main-thread recon in six phases and advisory (no state write);
# the Teacher locks the plan in phase plan. The gate is phase-agnostic; these rows are the compas.sh decisions.
gate_seed; keep
for l in e p a v g d; do
  hook "main: feelings READ-ONLY allowed in $l (model unset)" 0 pretool "$(mainagent feelings "" "$(printf 'TRACK: t:%s\nREAD-ONLY recon' "$l")")"
  hook "main: feelings READ-ONLY allowed in $l (model opus, ignored)" 0 pretool "$(mainagent feelings opus "$(printf 'TRACK: t:%s\nREAD-ONLY recon' "$l")")"
done
same 'main: feelings dispatches write no state'
hook 'main: feelings in quarantine denied' 2 pretool "$(mainagent feelings haiku "$(P t:q)")" 'TRACK: t:q; '
hook 'main: feelings without TRACK denied' 2 pretool "$(mainagent feelings haiku 'recon')" 'TRACK:' 't:a'
hook 'main: feelings with TRACK but no READ-ONLY denied' 2 pretool "$(mainagent feelings haiku "$(P t:e)")" 'TRACK: t:e; dispatch refused'
hook 'main: feelings with --write denied' 2 pretool "$(mainagent feelings haiku $'TRACK: t:e\nREAD-ONLY --write')" 'TRACK: t:e'
hook 'main: feelings with --background denied' 2 pretool "$(mainagent feelings haiku $'TRACK: t:e\nREAD-ONLY --background')" 'TRACK: t:e'
hook 'main: feelings on a strikes-3 entry quarantines at dispatch' 2 pretool "$(mainagent feelings haiku "$(P t:k)")" 'TRACK: t:k; reached'
ok_entry 'feelings quarantine: t:k quarantined' s1 't:k' '.phase == "quarantine"'
reset_dirs; cstate s1 "$(jq -nc --argjson e "$(E explore 1 '{"last_fail":{"class":"counted","open":true}}')" '{"t:e":$e}')"
hook 'main: feelings dispatch leaves an open FAIL open' 0 pretool "$(mainagent feelings haiku $'TRACK: t:e\nREAD-ONLY recon')"
ok_entry 'feelings dispatch: open FAIL still open, strikes 1' s1 't:e' '.last_fail == {"class":"counted","open":true} and .strikes == 1'
gate_seed; keep
hook 'main: plan Teacher with READ-ONLY allowed' 0 pretool "$(mainagent action '' $'TRACK: t:p\nREAD-ONLY review')"
same 'main: plan Teacher dispatch writes no state'
hook 'main: plan Teacher without READ-ONLY denied' 2 pretool "$(mainagent action '' "$(P t:p)")" 'TRACK: t:p'
hook 'main: plan Teacher with --write denied' 2 pretool "$(mainagent action '' $'TRACK: t:p\nREAD-ONLY --write')" 'TRACK: t:p'
hook 'main: plan Teacher with --background denied' 2 pretool "$(mainagent action '' $'TRACK: t:p\nREAD-ONLY --background')" 'TRACK: t:p'
hook 'main: execute Teacher denied (plan-lock is phase plan only)' 2 pretool "$(mainagent action '' $'TRACK: t:a\nREAD-ONLY review')" 'TRACK: t:a'
gate_seed; keep
hook 'stop: feelings stop is no change in explore' 0 subagent-stop "$(stp feelings 'recon notes' "$(LT e)")"; same 'feelings stop in explore'
hook 'stop: feelings stop is no change in plan' 0 subagent-stop "$(stp feelings $'x\nVERDICT: PASS' "$(LT p)")"; same 'feelings stop in plan'

# ---- Dispatch gating, child callers (spec Requirement 4 and the R1 mitigation, Requirement 6) ----
gate_seed; keep
hook 'child: t:a haiku allowed by its own grade' 0 pretool "$(childagent logic haiku "$(P t:a)" "$(LT a)")"
same 'child: allowed call writes no state'
hook 'child: t:a sonnet above its grade denied' 2 pretool "$(childagent logic sonnet "$(P t:a)" "$(LT a)")"
hook 'child: t:b sonnet at its grade allowed' 0 pretool "$(childagent logic sonnet "$(P t:b)" "$(LT b)")"
hook 'child: t:b haiku below its grade allowed' 0 pretool "$(childagent logic haiku "$(P t:b)" "$(LT b)")"
hook 'child: claude type denied' 2 pretool "$(childagent claude haiku "$(P t:b)" "$(LT b)")"
hook 'child: general-purpose type denied' 2 pretool "$(childagent general-purpose haiku "$(P t:b)" "$(LT b)")"
hook 'child: t:b opus above its grade denied' 2 pretool "$(childagent logic opus "$(P t:b)" "$(LT b)")"
hook 'child: t:c opus at its grade allowed' 0 pretool "$(childagent logic opus "$(P t:c)" "$(LT c)")"
hook 'child: t:c haiku below its grade allowed' 0 pretool "$(childagent logic haiku "$(P t:c)" "$(LT c)")"
hook 'child: strikes-3 entry grades opus, never quarantine-checked' 0 pretool "$(childagent logic opus "$(P t:k)" "$(LT k)")"
hook 'child: Explore denied' 2 pretool "$(childagent Explore haiku "$(P t:a)" "$(LT a)")"
hook 'child: Plan denied' 2 pretool "$(childagent Plan opus "$(P t:a)" "$(LT a)")"
hook 'child: Teacher denied' 2 pretool "$(childagent action '' $'TRACK: t:g\nREAD-ONLY review' "$(LT g)")"
hook 'child: feelings denied (recon is main-thread only)' 2 pretool "$(childagent feelings haiku "$(P t:e)" "$(LT e)")" 'may not call Explore, feelings or Plan'
hook 'child: absent transcript_path denied' 2 pretool "$(childagent logic haiku "$(P t:a)" -)" 'TRACK:' 't:a'
hook 'child: relative transcript_path denied' 2 pretool "$(childagent logic haiku "$(P t:a)" "tr/L-a.jsonl")" 'TRACK:' 't:a'
hook 'child: missing transcript file denied' 2 pretool "$(childagent logic haiku "$(P t:a)" "$TR/L-missing.jsonl")" 'TRACK:' 't:a'
hook 'child: transcript with no marker denied' 2 pretool "$(childagent logic haiku "$(P t:a)" "$(LT none)")" 'TRACK:' 't:a'
hook 'child: transcript with label . denied' 2 pretool "$(childagent logic haiku "$(P t:a)" "$(LT dot)")" 'TRACK:' 't:a'
hook 'child: transcript with unknown label denied' 2 pretool "$(childagent logic haiku "$(P t:a)" "$(LT zz)")" 'TRACK:' 't:a'
hook 'child: marker label differing from its transcript label denied (R1 a)' 2 pretool "$(childagent logic haiku "$(P t:b)" "$(LT a)")"
hook 'child: labelled call on a verify entry denied (R1 b)' 2 pretool "$(childagent logic haiku "$(P t:v)" "$(LT v)")"
hook 'child: labelled call on a quarantine entry denied (R1 b)' 2 pretool "$(childagent logic haiku "$(P t:q)" "$(LT q)")"
hook 'child: unlabelled call is not checked against phase' 0 pretool "$(childagent logic haiku 'no marker' "$(LT v)")"
same 'child: denials write no state'

# ---- Stop correlation (spec Requirement 6): each stop moves only the entry its transcript label names ----
gate_seed; keep
hook 'stop: Student stop moves its track execute -> verify' 0 subagent-stop "$(stp logic '' "$(LT a)")"
ok_entry 'student stop: t:a verify with executed' s1 't:a' '.phase == "verify" and .executed == true'
ok_entry 'student stop: t:b untouched' s1 't:b' '.phase == "execute" and .strikes == 1 and .executed == false'
gate_seed
hook 'stop: claude stop is no change' 0 subagent-stop "$(stp claude '' "$(LT b)")"
ok_entry 'claude stop: t:b stays execute' s1 't:b' '.phase == "execute" and .executed == false'
gate_seed; keep
hook 'stop: Explore stop in execute is no change' 0 subagent-stop "$(stp Explore '' "$(LT a)")"; same 'Explore in execute'
gate_seed
hook 'stop: Explore in explore moves to plan with explored' 0 subagent-stop "$(stp Explore '' "$(LT e)")"
ok_entry 'explore stop: t:e plan' s1 't:e' '.phase == "plan" and .explored == true'
gate_seed
hook 'stop: Explore in verify moves to grade' 0 subagent-stop "$(stp Explore '' "$(LT v)")"
ok_entry 'explore stop: t:v grade' s1 't:v' '.phase == "grade"'
gate_seed; keep
hook 'stop: logic in explore is no change (no recon fallback)' 0 subagent-stop "$(stp logic '' "$(LT e)")"; same 'logic stop in explore'
gate_seed; keep
hook 'stop: logic in verify is no change (no recon fallback)' 0 subagent-stop "$(stp logic '' "$(LT v)")"; same 'logic stop in verify'
gate_seed
hook 'stop: action PASS in plan moves to execute with planned' 0 subagent-stop "$(stp action $'plan locked\nVERDICT: PASS' "$(LT p)")"
ok_entry 'plan stop: t:p execute' s1 't:p' '.phase == "execute" and .planned == true'
gate_seed; keep
hook 'stop: Plan stop in plan is no change (Plan is retired)' 0 subagent-stop "$(stp Plan '' "$(LT p)")"; same 'Plan stop in plan'
gate_seed; keep
hook 'stop: action FAIL in plan stays plan, strikes unchanged' 0 subagent-stop "$(stp action $'x\nVERDICT: FAIL' "$(LT p)")"; same 'plan FAIL stop'
ok_entry 'plan FAIL: t:p still plan, strikes 0' s1 't:p' '.phase == "plan" and .strikes == 0 and .planned == false'
gate_seed; keep
hook 'stop: action with no verdict in plan is no change' 0 subagent-stop "$(stp action 'the plan is still running' "$(LT p)")"; same 'plan no-verdict stop'
gate_seed; keep
hook 'stop: logic in plan without plan_pending is no change' 0 subagent-stop "$(stp logic '' "$(LT p)")"; same 'plan stop without plan_pending'
gate_seed; keep
hook 'stop: Student stop on a quarantine entry is no change' 0 subagent-stop "$(stp logic '' "$(LT q)")"; same 'quarantine stop'
gate_seed; keep
hook 'stop: Student stop on a done entry is no change' 0 subagent-stop "$(stp logic '' "$(LT d)")"; same 'done stop'
gate_seed; keep
hook 'stop: unresolved label makes no change and prints one note' 0 subagent-stop "$(stp logic '' "$(LT none)")" 'compas:'; same 'unresolved stop'
gate_seed; keep
hook 'stop: unknown label makes no change and prints one note' 0 subagent-stop "$(stp logic '' "$(LT zz)")" 'compas:'; same 'unknown-label stop'
gate_seed; keep
hook 'stop: absent agent_transcript_path makes no change' 0 subagent-stop "$(stp logic '' -)"; same 'absent path stop'
gate_seed; keep
hook 'stop: relative agent_transcript_path makes no change' 0 subagent-stop "$(stp logic '' "tr/L-a.jsonl")"; same 'relative path stop'

# ---- Teacher stops (spec Requirements 6 and 13): PASS, counted FAIL, and no quarantine at the stop ----
cstate s1 "$(jq -nc --argjson g "$(E grade 2 '{"last_fail":{"class":"counted","open":true}}')" --argjson a "$(E execute 1)" '{"t:g":$g,"t:a":$a}')"
hook 'teacher PASS: t:g done, strikes 0, last_fail cleared' 0 subagent-stop "$(stp action $'report\nVERDICT: PASS' "$(LT g)")"
ok_entry 'teacher PASS entry' s1 't:g' '.phase == "done" and .strikes == 0 and .last_fail == null'
ok_entry 'teacher PASS leaves the other track' s1 't:a' '.phase == "execute" and .strikes == 1'
cstate s1 "$(jq -nc --argjson g "$(E grade 1 '{"executed":true}')" --argjson a "$(E execute 1)" '{"t:g":$g,"t:a":$a}')"
hook 'teacher FAIL: counted strike, back to execute' 0 subagent-stop "$(stp action $'x\nVERDICT: FAIL' "$(LT g)")"
ok_entry 'teacher FAIL entry' s1 't:g' '.phase == "execute" and .strikes == 2 and .executed == false and .last_fail.class == "counted" and .last_fail.open == true'
check 'teacher FAIL writes no marker' test ! -e "$COMPAS_STATE_DIR/quarantine/t:g.json"
ok_entry 'teacher FAIL leaves the other track' s1 't:a' '.phase == "execute" and .strikes == 1'
cstate s1 "$(jq -nc --argjson g "$(E grade 2)" --argjson a "$(E execute 1)" '{"t:g":$g,"t:a":$a}')"
hook 'teacher FAIL reaching 3 does not quarantine at the stop' 0 subagent-stop "$(stp action $'x\nVERDICT: FAIL' "$(LT g)")"
ok_entry 'FAIL at 3: execute, not quarantine' s1 't:g' '.phase == "execute" and .strikes == 3 and .last_fail.open == true'
check 'FAIL at 3: no marker' test ! -e "$COMPAS_STATE_DIR/quarantine/t:g.json"
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" --argjson a "$(E execute 1)" '{"t:g":$g,"t:a":$a}')"
keep
hook 'teacher PASS with an unresolved label makes no change' 0 subagent-stop "$(stp action $'VERDICT: PASS' "$(LT none)")"; same 'unresolved teacher stop'
keep
hook 'teacher stop with no verdict makes no change and prints one note' 0 subagent-stop "$(stp action '' "$(LT g)")" 'compas:'; same 'no-verdict teacher stop'
gate_seed; keep
hook 'action stop outside grade is no change' 0 subagent-stop "$(stp action $'VERDICT: PASS' "$(LT a)")"; same 'action stop in execute'

# ---- Teacher verdicts per track from the message and from the transcript handback (ported from router.test.sh) ----
U() { rec 'TRACK: t:a'; }
AH() { jq -nc --arg m "$1" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:"done"},{type:"tool_use",name:"SubagentHandback",input:{message:$m}}]}}'; }
AT() { jq -nc --arg m "$1" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$m}]}}'; }
ahbig() { { head -c "$1" /dev/zero | tr '\0' 'y'; printf '\n%s' "$2"; } | jq -Rsc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:.}}]}}'; }
{ U; AH $'analysis\nVERDICT: PASS'; } >"$TR/V-pass.jsonl"
{ U; AH $'notes\nVERDICT: FAIL'; } >"$TR/V-fail.jsonl"
{ U; AH $'VERDICT: PASS\r\n\n  \n'; } >"$TR/V-crlf.jsonl"
{ U; AT 'VERDICT: PASS'; } >"$TR/V-nohb.jsonl"
{ U; AH 'VERDICT: PASS'; AH 'later notes, no verdict'; } >"$TR/V-earlier.jsonl"
{ AH 'VERDICT: FAIL'; U; AH 'VERDICT: PASS'; } >"$TR/V-lastwins.jsonl"
{ U; AH 'VERDICT: FAIL'; AH 'VERDICT: PASS  '; } >"$TR/V-trailing.jsonl"
{ U; jq -nc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:5}}]}}'; } >"$TR/V-nonstring.jsonl"
{ U; AH 'VERDICT: PASS'; jq -nc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:["VERDICT: PASS"]}}]}}'; } >"$TR/V-lastnonstr.jsonl"
{ U; AH 'VERDICT: PASS'; jq -nc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{}}]}}'; } >"$TR/V-lastnomsg.jsonl"
printf 'not json\n{"truncated":\n' >"$TR/V-garbage.jsonl"; : >"$TR/V-empty.jsonl"; mkdir -p "$TR/V-dir.jsonl"
{ U; head -c 3000000 /dev/zero | tr '\0' 'x'; echo; AH 'VERDICT: PASS'; } >"$TR/V-bigprefix.jsonl"
{ U; AH 'VERDICT: FAIL'; head -c 1100000 /dev/zero | tr '\0' 'x'; echo; } >"$TR/V-early.jsonl"
{ AH 'VERDICT: PASS'; head -c 3000000 /dev/zero | tr '\0' 'x'; echo; } >"$TR/V-bigsuffix.jsonl"
{ U; ahbig 200000 'VERDICT: FAIL'; } >"$TR/V-hugefail.jsonl"
{ U; ahbig 200000 'VERDICT: PASS'; } >"$TR/V-hugepass.jsonl"
{ U; ahbig 300000 ''; } >"$TR/V-hugenoverdict.jsonl"
mkfifo "$TR/V-fifo.jsonl"
{ U; AH 'VERDICT: PASS'; } >"$T/outside/V-pass.jsonl"; ln -s "$T/outside/V-pass.jsonl" "$TR/V-link.jsonl"
cp "$TR/V-pass.jsonl" "$TR/V-emb"; cp "$TR/V-pass.jsonl" "$TR/V-emb"$'\n'"ed.jsonl"; cp "$TR/V-pass.jsonl" "$TR/V-cr.jsonl"$'\r'
# vt NAME MESSAGE TRANSCRIPT WANT: WANT is done (PASS), fail (FAIL: execute, one strike) or same (no change); t:b never changes.
vt() {
  local ph st
  case $4 in done) ph=done st=0 ;; fail) ph=execute st=1 ;; same) ph=grade st=0 ;; esac
  seed_vt
  hook "verdict $1" 0 subagent-stop "$(stp action "$2" "$3")"
  ok_entry "verdict $1" s1 't:a' ".phase == \"$ph\" and .strikes == $st"
  ok_entry "verdict $1 other track" s1 't:b' '.phase == "execute" and .strikes == 1 and .executed == false'
}
vt 'message PASS, labelled transcript with no handback' 'VERDICT: PASS' "$TR/V-nohb.jsonl" done
vt 'message FAIL, passing transcript' 'VERDICT: FAIL' "$TR/V-pass.jsonl" fail
vt 'message non-verdict last line falls back to transcript' $'VERDICT: PASS\nthanks' "$TR/V-fail.jsonl" fail
vt 'message PASS on a FIFO: label unresolved, no change' 'VERDICT: PASS' "$TR/V-fifo.jsonl" same
vt 'transcript PASS' '' "$TR/V-pass.jsonl" done
vt 'transcript FAIL' '' "$TR/V-fail.jsonl" fail
vt 'transcript CRLF and blank lines' '' "$TR/V-crlf.jsonl" done
vt 'text-only handback is not a verdict' '' "$TR/V-nohb.jsonl" same
vt 'verdict not on the last handback' '' "$TR/V-earlier.jsonl" same
vt 'last handback wins' '' "$TR/V-lastwins.jsonl" done
vt 'trailing space is not an exact verdict' '' "$TR/V-trailing.jsonl" same
vt 'non-string last handback' '' "$TR/V-nonstring.jsonl" same
vt 'last handback array message' '' "$TR/V-lastnonstr.jsonl" same
vt 'last handback without message' '' "$TR/V-lastnomsg.jsonl" same
vt 'garbage transcript' '' "$TR/V-garbage.jsonl" same
vt 'empty transcript' '' "$TR/V-empty.jsonl" same
vt 'directory' '' "$TR/V-dir.jsonl" same
vt 'missing transcript' '' "$TR/V-missing.jsonl" same
vt 'no transcript path' '' '' same
vt 'verdict in the last 1 MiB, label early' '' "$TR/V-bigprefix.jsonl" done
vt 'verdict beyond the last 1 MiB, label early' '' "$TR/V-early.jsonl" same
vt 'verdict beyond the last 1 MiB, no label' '' "$TR/V-bigsuffix.jsonl" same
vt 'huge FAIL message' '' "$TR/V-hugefail.jsonl" fail
vt 'huge PASS message' '' "$TR/V-hugepass.jsonl" done
vt 'huge message without verdict' '' "$TR/V-hugenoverdict.jsonl" same
vt 'FIFO is never opened' '' "$TR/V-fifo.jsonl" same
vt 'outside the root' '' "$T/outside/V-pass.jsonl" same
vt 'symlink out of the root' '' "$TR/V-link.jsonl" same
vt 'dot-dot segment' '' "$TR/../tr/V-pass.jsonl" same
vt 'dot-dot escape from the root' '' "$TR/../../outside/V-pass.jsonl" same
vt 'relative path' '' 'tr/V-pass.jsonl' same
vt 'the root itself' '' "$ROUTER_TRANSCRIPT_ROOT" same
vt 'path with trailing newline' '' "$TR/V-pass.jsonl"$'\n' same
vt 'path with embedded newline' '' "$TR/V-emb"$'\n'"ed.jsonl" same
vt 'path with trailing CR' '' "$TR/V-cr.jsonl"$'\r' same
vt 'clean name of the newline-free copy' '' "$TR/V-emb" done
# A root with a trailing newline is rejected (compared with a sentinel, never stripped): no verdict, no change.
seed_vt; printf '%s' "$(stp action '' "$TR/V-pass.jsonl")" | ROUTER_TRANSCRIPT_ROOT="$T/projects"$'\n' bash "$G" subagent-stop >/dev/null 2>&1; rcn=$?
n=$((n+1)); [[ $rcn == 0 ]] || fail "root with trailing newline: rc=$rcn"
ok_entry 'root with trailing newline gives no verdict' s1 't:a' '.phase == "grade" and .strikes == 0'
# Default transcript root is $HOME/.claude/projects when ROUTER_TRANSCRIPT_ROOT is unset.
mkdir -p "$T/home/.claude/projects"; { rec 'TRACK: t:a'; AH 'VERDICT: PASS'; } >"$T/home/.claude/projects/p.jsonl"
seed_vt; printf '%s' "$(stp action '' "$T/home/.claude/projects/p.jsonl")" | env -u ROUTER_TRANSCRIPT_ROOT HOME="$T/home" bash "$G" subagent-stop >/dev/null 2>&1
n=$((n+1)); [[ $? == 0 ]] || fail 'default root: rc'
ok_entry 'default root transcript is read' s1 't:a' '.phase == "done" and .strikes == 0'

# ---- session-start contract (spec Requirement 8, Hook entry points; Requirement 2; Requirement 5, Cleanup) ----
reset_dirs
hook 'session-start: new session gets a fresh per-track state' 0 session-start '{"session_id":"ss-new"}'
check 'session-start: fresh state shape' jq -e '.session_id == "ss-new" and .repo_tier == "unknown" and .tracks == {}' "$COMPAS_STATE_DIR/ss-new.json"
cstate ss-keep "$(jq -nc --argjson a "$(E execute 2 '{"last_fail":{"class":"counted","open":true}}')" '{"t:a":$a}')"
cp "$COMPAS_STATE_DIR/ss-keep.json" "$T/scratch/before"
hook 'session-start: valid per-track state accepted' 0 session-start '{"session_id":"ss-keep"}'
check 'session-start: valid per-track state not rewritten' cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/ss-keep.json"
printf '%s' '{"session_id":"ss-bad","repo_tier":"unknown","tracks":{"t:a":{"phase":"bogus"}}}' >"$COMPAS_STATE_DIR/ss-bad.json"
cp "$COMPAS_STATE_DIR/ss-bad.json" "$T/scratch/before"
hook 'session-start: invalid per-track state denied' 2 session-start '{"session_id":"ss-bad"}' 'bad compas state'
check 'session-start: invalid state left unchanged' cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/ss-bad.json"
seed ss-leg "$(lgj '{"plan_phase":"t:m","strikes":1,"plan_pending":true}')"
hook 'session-start: legacy state imports as one entry' 0 session-start '{"session_id":"ss-leg"}'
ok_entry 'session-start import key' ss-leg 't:m' '.phase == "execute" and .strikes == 1 and .plan_pending == true'
legacy_same 'session-start: legacy file untouched' ss-leg
seed ss-nin "$(lgj '{"strikes":-1}')"
hook 'session-start: non-importable legacy: one note, exit 0' 0 session-start '{"session_id":"ss-nin"}' 'not importable'
check 'session-start: non-importable writes no compas state' test ! -e "$COMPAS_STATE_DIR/ss-nin.json"
legacy_same 'session-start: non-importable legacy untouched' ss-nin
for pl in '' 'not json' '{"session_id":"ss-two"}{"session_id":"ss-two"}' '[{"session_id":"ss-arr"}]' '"ss-str"' '{"session_id":"ss-trail"} garbage'; do
  hook "session-start: malformed payload [$pl] denied" 2 session-start "$pl" 'bad payload'
done
check 'session-start: malformed payloads write no state' test ! -e "$COMPAS_STATE_DIR/ss-trail.json"
reset_dirs; mkdir -p "$COMPAS_STATE_DIR/quarantine"
cstate old-u "$(jq -nc --argjson a "$(E execute 1)" '{"t:a":$a}')"; touch -d '60 days ago' "$COMPAS_STATE_DIR/old-u.json"
cstate old-q "$(jq -nc --argjson q "$(E quarantine 3)" '{"t:q":$q}')"; touch -d '60 days ago' "$COMPAS_STATE_DIR/old-q.json"
cstate fresh-u "$(jq -nc --argjson a "$(E execute 0)" '{"t:a":$a}')"
printf '{"label":"t:q","session_id":"old-q","repo_root":"/x","timestamp":"2026-01-01T00:00:00Z"}' >"$COMPAS_STATE_DIR/quarantine/t:q.json"
touch -d '60 days ago' "$COMPAS_STATE_DIR/quarantine/t:q.json"
hook 'session-start: cleanup pass for a new session' 0 session-start '{"session_id":"ss-clean"}'
check 'cleanup: stale unquarantined session deleted' test ! -e "$COMPAS_STATE_DIR/old-u.json"
check 'cleanup: stale session with a quarantine entry kept' test -f "$COMPAS_STATE_DIR/old-q.json"
check 'cleanup: fresh session kept' test -f "$COMPAS_STATE_DIR/fresh-u.json"
check 'cleanup: marker kept whatever its age' test -f "$COMPAS_STATE_DIR/quarantine/t:q.json"
check 'cleanup: new session state created' test -f "$COMPAS_STATE_DIR/ss-clean.json"
cstate ss-old "$(jq -nc --argjson a "$(E execute 2)" '{"t:a":$a}')"; touch -d '60 days ago' "$COMPAS_STATE_DIR/ss-old.json"
hook 'session-start: stale current session without quarantine gets a fresh state' 0 session-start '{"session_id":"ss-old"}'
check 'stale current session is fresh' jq -e '.tracks == {}' "$COMPAS_STATE_DIR/ss-old.json"
cstate ss-oq "$(jq -nc --argjson q "$(E quarantine 3)" '{"t:q":$q}')"; touch -d '60 days ago' "$COMPAS_STATE_DIR/ss-oq.json"
hook 'session-start: stale current session with a quarantine entry accepted' 0 session-start '{"session_id":"ss-oq"}'
check 'stale quarantined current session kept' jq -e '.tracks["t:q"].phase == "quarantine"' "$COMPAS_STATE_DIR/ss-oq.json"
RX=$T/scratch/repo2; mkdir -p "$RX/sub"; git -C "$RX" init -q 2>/dev/null; RXC=$(cd -P "$RX" && pwd -P)
reset_dirs; seed cw1 "$(lgj '{"plan_phase":"t:cw","phase":"quarantine","strikes":3}')"
n=$((n+1)); (cd "$RX/sub" && printf '%s' '{"session_id":"cw1"}' | bash "$G" session-start >/dev/null 2>&1) || fail 'session-start without cwd: rc'
n=$((n+1)); jq -e --arg r "$RXC" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:cw.json" >/dev/null 2>&1 || fail "session-start without cwd: marker repo_root is not $RXC"
reset_dirs; seed cw2 "$(lgj '{"plan_phase":"t:cw","phase":"quarantine","strikes":3}')"
n=$((n+1)); (cd "$RX/sub" && printf '%s' '{"session_id":"cw2","cwd":""}' | bash "$G" session-start >/dev/null 2>&1) || fail 'session-start with empty cwd: rc'
n=$((n+1)); jq -e --arg r "$RXC" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:cw.json" >/dev/null 2>&1 || fail "session-start with empty cwd: marker repo_root is not $RXC"
reset_dirs; seed cw3 "$(lgj '{"plan_phase":"t:cw","phase":"quarantine","strikes":3}')"
n=$((n+1)); (cd "$T" && printf '%s' "{\"session_id\":\"cw3\",\"cwd\":\"$RX/sub\"}" | bash "$G" session-start >/dev/null 2>&1) || fail 'session-start with payload cwd: rc'
n=$((n+1)); jq -e --arg r "$RXC" '.repo_root == $r' "$COMPAS_STATE_DIR/quarantine/t:cw.json" >/dev/null 2>&1 || fail "session-start with payload cwd: marker repo_root is not $RXC"
printf '%s' '{"session_id":"s1"}' | bash "$G" session-start-x >"$T/scratch/out" 2>"$T/scratch/err"; rcu=$?
n=$((n+1)); [[ $rcu == 2 ]] || fail "unknown hook subcommand: rc=$rcu"
n=$((n+1)); grep -q 'usage:' "$T/scratch/err" || fail 'unknown hook subcommand: usage message missing'

# ---- Main-thread Write guard (spec Requirement 8 pretool; router.sh denies these four tools for the main thread, allows child callers) ----
toolpl() { jq -nc --arg t "$1" --arg c "$T/scratch" --arg a "$2" '{session_id:"s1",cwd:$c,tool_name:$t} + (if $a == "" then {} else {agent_id:$a} end)'; }
gate_seed; keep
for tool in Write Edit MultiEdit NotebookEdit; do
  hook "main: $tool denied" 2 pretool "$(toolpl "$tool" '')" 'compas:'
done
same 'main-thread write tools write no state'
hook 'child: Write allowed as router.sh does' 0 pretool "$(toolpl Write c1)"
hook 'child: Edit allowed as router.sh does' 0 pretool "$(toolpl Edit c1)"
same 'child write tools write no state'

# ---- Teacher verdicts: NUL rejection (compas.sh transcript path, \u0000 never stripped) and token validation (ported from router.test.sh 56-68 and 51-54) ----
# nulpath PATH: stop payload whose agent_transcript_path carries a NUL (\u0000 escape), with an empty message.
nulpath() { jq -nc --arg c "$T/scratch" --arg p "$1" '{session_id:"s1",cwd:$c,agent_type:"action",last_assistant_message:"",agent_transcript_path:($p+"\u0000")}'; }
# nulmsg MESSAGE TRANSCRIPT: stop payload whose message carries a trailing NUL.
nulmsg() { jq -nc --arg c "$T/scratch" --arg m "$1" --arg p "$2" '{session_id:"s1",cwd:$c,agent_type:"action",last_assistant_message:($m+"\u0000"),agent_transcript_path:$p}'; }
seed_vt; hook 'NUL in transcript path: not stripped, no change' 0 subagent-stop "$(nulpath "$TR/V-pass.jsonl")"
ok_entry 'NUL path leaves the grade entry' s1 't:a' '.phase == "grade" and .strikes == 0'
seed_vt; hook 'NUL after a PASS message: no verdict, no change' 0 subagent-stop "$(nulmsg 'VERDICT: PASS' "$TR/V-nohb.jsonl")"
ok_entry 'NUL message leaves the grade entry' s1 't:a' '.phase == "grade" and .strikes == 0'
seed_vt; hook 'NUL after a FAIL message on a passing transcript: no change' 0 subagent-stop "$(nulmsg 'VERDICT: FAIL' "$TR/V-pass.jsonl")"
ok_entry 'NUL FAIL message is not stripped to FAIL: transcript PASS decides' s1 't:a' '.phase == "done" and .strikes == 0'
# vm NAME MESSAGE WANT: message verdicts on a labelled transcript with no handback, so only the message decides.
vm() { vt "$1" "$2" "$TR/V-nohb.jsonl" "$3"; }
vm 'token: PASS with text after it' $'VERDICT: PASS\nmore text' same
vm 'token: FAIL with trailing newline' $'VERDICT: FAIL\n' fail
vm 'token: last verdict line wins' $'x\nVERDICT: FAIL\nVERDICT: PASS' done
vm 'token: PASS with CRLF' $'VERDICT: PASS\r\n' done
vm 'token: PASS with trailing blank lines' $'VERDICT: PASS\n  \n\n' done
vm 'token: PASS after text and blank lines' $'x\nVERDICT: PASS\n\n  \n' done
vm 'token: bare PASS' 'VERDICT: PASS' done
vm 'token: leading spaces are not exact' '  VERDICT: PASS' same
vm 'token: trailing spaces are not exact' 'VERDICT: PASS  ' same
vm 'token: FAIL with trailing space is not exact' 'VERDICT: FAIL ' same
vm 'token: leading tab is not exact' $'\tVERDICT: PASS' same
vm 'token: trailing tab is not exact' $'VERDICT: PASS\t' same
vm 'token: double CR is not exact' $'VERDICT: PASS\r\r' same
vm 'token: two verdicts on one line' 'Emit VERDICT: PASS or VERDICT: FAIL' same
vm 'token: bold verdict is not exact' $'notes\n**VERDICT: PASS**' same
vm 'token: PASS then FAIL last line wins FAIL' $'VERDICT: PASS\nVERDICT: FAIL' fail

# ---- Residual R1 and its mitigation (spec Requirement 6; plan Phase 3 R1 task) ----
gate_seed; patch s1 '.tracks["t:a"].recon_pending = true'; keep
hook 'residual R1: same-label grandchild stop advances execute -> verify' 0 subagent-stop "$(stp logic '' "$(LT a)")"
ok_entry 'residual R1: t:a verify, executed, recon_pending consumed' s1 't:a' '.phase == "verify" and .executed == true and .recon_pending == false'
gate_seed; keep
hook 'R1 mitigation: child dispatch above its own track grade denied' 2 pretool "$(childagent logic opus "$(P t:a)" "$(LT a)")" 'compas:'
hook 'R1 mitigation: child TRACK label differs from its transcript label denied' 2 pretool "$(childagent logic haiku "$(P t:b)" "$(LT a)")" 'compas:'
hook 'R1 mitigation: labelled child call on a verify entry denied' 2 pretool "$(childagent logic haiku "$(P t:v)" "$(LT v)")" 'compas:'
hook 'R1 mitigation: labelled main-thread dispatch the phase rejects denied' 2 pretool "$(mainagent logic haiku "$(P t:v)")" 'compas:'
same 'R1 mitigation denials write no state'

# ---- Residual R2 (spec Requirements 4 and 6; plan Phase 3 R2 task): a foreign transcript with a valid known label selects that entry ----
gate_seed; keep
hook 'residual R2: foreign transcript with valid label selects t:b (sonnet allowed)' 0 pretool "$(childagent logic sonnet "$(P t:b)" "$(LT b)")"
hook 'residual R2: selected t:b, opus above its grade denied' 2 pretool "$(childagent logic opus "$(P t:b)" "$(LT b)")" 'compas:'
hook 'R2: unresolved label denies' 2 pretool "$(childagent logic haiku "$(P t:a)" "$(LT none)")" 'TRACK:'
hook 'R2: unknown label denies' 2 pretool "$(childagent logic haiku "$(P t:a)" "$(LT zz)")" 'TRACK:'
hook 'R2 mitigation: label differs from the selected transcript label denied' 2 pretool "$(childagent logic sonnet "$(P t:c)" "$(LT b)")" 'compas:'
hook 'R2 mitigation: labelled call on a selected entry not in execute denied' 2 pretool "$(childagent logic haiku "$(P t:v)" "$(LT v)")" 'compas:'
same 'R2 denials write no state'

# ---- Student guards (spec Requirement 12): reset, phase and learning Bash guards on pretool, plus router.test.sh guard cases against compas.sh ----
bp() { jq -nc --arg c "$1" --arg cw "$T/scratch" '{session_id:"s1",cwd:$cw,tool_name:"Bash",tool_input:{command:$c}}'; }
cbp() { jq -nc --arg c "$1" --arg cw "$T/scratch" '{session_id:"s1",cwd:$cw,agent_id:"c1",tool_name:"Bash",tool_input:{command:$c}}'; }
gate_seed; keep
for cmd in 'compas.sh reset' 'bash config/.claude/hooks/compas.sh reset' '/example/repo/config/.claude/hooks/compas.sh reset --track t:p1' 'CLAUDE_SESSION_ID=s1 compas.sh reset' 'COMPAS_STATE_DIR=/x bash compas.sh reset --session s1' 'cd x && bash compas.sh reset' 'bash config/.claude/hooks/compas.sh reset --session s1' 'bash config/.claude/hooks/router.sh reset' 'router.sh reset' 'ROUTER_STATE_DIR=/x bash router.sh reset'; do
  hook "main reset denied: $cmd" 2 pretool "$(bp "$cmd")" 'compas:'
done
for cmd in 'compas.sh reset' 'bash compas.sh reset --track t:p1' 'compas.sh phase t:p2' 'bash config/.claude/hooks/compas.sh phase --session s1 t:p2' 'ls && compas.sh phase t:p2' 'compas.sh learning t:p1' 'bash compas.sh learning t:p1' 'ls && compas.sh learning t:p1' 'router.sh reset --session s1' 'router.sh phase --session s1 p2'; do
  hook "child denied: $cmd" 2 pretool "$(cbp "$cmd")" 'compas:'
done
same 'Bash guard denials write no state'
for cmd in 'bash config/.claude/hooks/compas.sh phase --session s1 t:p2' 'compas.sh phase t:p1' 'compas.sh learning t:p1' 'bash config/.claude/hooks/router.sh phase --session s1 phase-2' 'router.sh phase p1' 'bash compas.sh resetx' 'echo compas.sh' 'grep -n reset compas.sh'; do
  hook "main allowed: $cmd" 0 pretool "$(bp "$cmd")"
done
for cmd in 'echo compas.sh reset' 'grep -n reset compas.sh' 'bash compas.sh resetx'; do
  hook "child allowed: $cmd" 0 pretool "$(cbp "$cmd")"
done
# Main-thread test guard (TEST_RE on the command with quoted text blanked by strip_q): quoted prose is allowed, real runs denied.
for cmd in 'make test' 'cd src/x && make test' 'echo ok; make test' 'FOO=1 make test' 'npm run test:unit' 'bash x.test.sh' 'echo "$(make test)"' 'echo "x `make test`"' "echo \$'\\'' ; make test" 'echo "a" ; make test' 'echo "x\"" ; make test' 'echo "a" && bash x.test.sh' 'echo "a" && npm run test:unit' 'echo "$(make test)" && echo '"'x'" 'echo `make test`' 'echo "$(echo "x"; make test)"' 'echo "$(printf "a"; make test)"' 'echo "x; make test' "echo 'x; make test"; do
  hook "main test denied: $cmd" 2 pretool "$(bp "$cmd")" 'main thread may not run tests'
done
for cmd in 'gh issue comment 1 --body "ran checks (make test) clean"' 'git commit -m "chore: note; pytest runs later"' 'echo "make test"' "git commit -m 'fix: run; go test not needed'" 'gh pr create --body "see (bats) output"' 'git commit -m "docs: mention make test in body"' 'gh pr create --body "Ran pytest locally"'; do
  hook "main test allowed (quoted): $cmd" 0 pretool "$(bp "$cmd")"
done
# Known best-effort limits (main thread, allowed): a test run nested in a shell -c string is not matched.
hook 'main test known gap: bash -c "make test"' 0 pretool "$(bp 'bash -c "make test"')"
hook "main test known gap: echo x | sh -c 'npm test'" 0 pretool "$(bp "echo x | sh -c 'npm test'")"
# More known gaps (allowed): quoted command word, newline-separated command, heredoc body.
hook 'main test known gap: "make" test' 0 pretool "$(bp '"make" test')"
hook 'main test known gap: newline-separated make test' 0 pretool "$(bp $'echo start\nmake test')"
hook 'main test known gap: bash heredoc' 0 pretool "$(bp $'bash <<EOF\nmake test\nEOF')"
# Long command: stripping skipped above 4096 bytes (fail-closed), so a test word is denied.
hook 'main test denied: long command' 2 pretool "$(bp "echo \"$(printf 'a%.0s' {1..5000})\"; make test")" 'main thread may not run tests'
hook 'child allowed: echo "make test"' 0 pretool "$(cbp 'echo "make test"')"
# Phase 1 (i38): N2, N3, N5 and N6b were red before the implementation and now guard it. A backtick code span in a heredoc body that names the phase command is data, not a command (N6b); a bare body line is already data (N6a); command position stays denied (N7). N7b, N7c, N7d guard that the guard change keys on quoted-delimiter heredoc bodies only.
hook 'N6a: child heredoc body line naming a phase command allowed' 0 pretool "$(cbp $'cat <<\'EOT\'\ncompas.sh phase t:a explore\nEOT')"
hook 'N6b: backtick code span in child heredoc body allowed' 0 pretool "$(cbp $'cat <<\'EOT\'\nUse `compas.sh phase t:a explore` to log it\nEOT')"
hook 'N7: child phase command at command position denied' 2 pretool "$(cbp 'compas.sh phase t:a explore')" 'compas:'
hook 'N7b: unquoted heredoc backtick code span naming phase command denied' 2 pretool "$(cbp $'cat <<EOT\nUse `compas.sh phase t:a explore` to log it\nEOT')" 'compas:'
hook 'N7c: bare backtick command substitution at command position denied' 2 pretool "$(cbp $'echo `compas.sh phase t:a explore`')" 'compas:'
hook 'N7d: dollar-paren command substitution at command position denied' 2 pretool "$(cbp $'echo $(compas.sh phase t:a explore)')" 'compas:'
hook 'N7e: newline-separated command-position phase call denied' 2 pretool "$(cbp $'echo ok\ncompas.sh phase t:a explore')" 'compas:'
hook 'N8a: comment-hidden heredoc opener denied' 2 pretool "$(cbp $'# cat <<\'X\'\ncompas.sh phase t:a explore\nX')" 'compas:'
hook 'N8b: dq-string-hidden heredoc opener denied' 2 pretool "$(cbp $'echo "<<\'X\'"\ncompas.sh phase t:a explore\nX')" 'compas:'
hook 'N8c: opener inside unquoted heredoc body denied' 2 pretool "$(cbp $'cat <<EOT\necho <<\'Z\'\nEOT\ncompas.sh phase t:a explore\nZ')" 'compas:'
hook 'N8d: here-string is no heredoc, phase call denied' 2 pretool "$(cbp $'cat <<< x\ncompas.sh phase t:a explore')" 'compas:'
hook 'N8e: tab-indented quoted dash heredoc body allowed' 0 pretool "$(cbp $'cat <<-\'EOT\'\n\tcompas.sh phase t:a explore\n\tEOT')"
hook 'N9a: child newline-separated reset call denied' 2 pretool "$(cbp $'echo ok\ncompas.sh reset')" 'compas:'
hook 'N9b: child newline-separated learning call denied' 2 pretool "$(cbp $'echo ok\ncompas.sh learning t:a')" 'compas:'
hook 'N9c: main thread newline-separated reset call denied' 2 pretool "$(bp $'echo ok\ncompas.sh reset')" 'compas:'
# Issue 17 (guard_unq): quoted, backslash-split and escaped-space script names reach the reset, phase and learning guards.
# fm forms: VERB is replaced by the verb and args. Positives: reset on main and child, phase and learning on child only.
fm=("'/x/compas.sh' VERB" '"/x/compas.sh" VERB' 'c\ompas.sh VERB' "comp''as.sh VERB" "\$'/x/compas.sh' VERB" "\$'compas.sh' VERB" '$"compas.sh" VERB' $'comp\\\nas.sh VERB' "sp\\ ace/'compas.sh' VERB" "'compas.sh' VERB --session s1" "echo ok; 'compas.sh' VERB")
for fx in "${fm[@]}"; do cmd=${fx//VERB/reset}; hook "issue17 reset main denied: $cmd" 2 pretool "$(bp "$cmd")" 'compas:'; hook "issue17 reset child denied: $cmd" 2 pretool "$(cbp "$cmd")" 'compas:'; done
for fx in "${fm[@]}"; do cmd=${fx//VERB/phase t:p2}; hook "issue17 phase child denied: $cmd" 2 pretool "$(cbp "$cmd")" 'compas:'; done
for fx in "${fm[@]}"; do cmd=${fx//VERB/learning t:p1}; hook "issue17 learning child denied: $cmd" 2 pretool "$(cbp "$cmd")" 'compas:'; done
# Continuation and body-hiding: any backslash-newline disables heredoc stripping for phase (fail-closed).
hook 'issue17 continuation: quoted heredoc opener ending in backslash-newline, phase on next line denied (child)' 2 pretool "$(cbp $'cat <<\'EOT\' \\\n; \'compas.sh\' phase t:p2\nEOT')" 'compas:'
hook 'issue17 body-hiding: quoted heredoc body line ending in backslash, phase line denied (child)' 2 pretool "$(cbp $'cat <<\'EOT\'\nnote \\\ncompas.sh phase t:p2\nEOT')" 'compas:'
# Negatives: quoted prose and non-command-position uses stay allowed on main and child.
for cmd in "echo 'compas.sh reset'" 'echo "compas.sh reset"' "grep -rn 'compas.sh reset' docs" "'/x/compas.sh' resetx" "'/x/compas.sh' status" "git commit -m 'docs: run compas.sh reset later'" "gh issue comment 1 --body 'ran compas.sh reset'" 'echo $HOME compas.sh reset' "echo \\; 'compas.sh' reset"; do hook "issue17 allowed main: $cmd" 0 pretool "$(bp "$cmd")"; hook "issue17 allowed child: $cmd" 0 pretool "$(cbp "$cmd")"; done
for cmd in "printf '%s\\n' 'compas.sh phase t:p2'" "echo 'compas.sh learning t:p1'"; do hook "issue17 allowed child: $cmd" 0 pretool "$(cbp "$cmd")"; done
for cmd in "'/x/compas.sh' phase t:p2" "'/x/compas.sh' learning t:p1"; do hook "issue17 allowed main (no phase or learning guard): $cmd" 0 pretool "$(bp "$cmd")"; done
# Raw-only regression: escaped space before a plain name is still denied on both sides.
hook 'issue17 raw escaped-space reset denied main' 2 pretool "$(bp "sp\\ ace/compas.sh reset")" 'compas:'
hook 'issue17 raw escaped-space reset denied child' 2 pretool "$(cbp "sp\\ ace/compas.sh reset")" 'compas:'
# f-pins: accepted over-blocks, fail-closed on the human-only reset control. Do not relax without a plan change.
for cmd in "echo \"a;\" 'compas.sh reset'; git commit -m \"docs; 'compas.sh' reset\"; echo 'a;' compas.sh reset" $'echo "notes\n\'compas.sh\' reset"'; do hook "issue17 f-pin main denied: $cmd" 2 pretool "$(bp "$cmd")" 'compas:'; hook "issue17 f-pin child denied: $cmd" 2 pretool "$(cbp "$cmd")" 'compas:'; done
hook 'issue17 f3 pin: unrelated continuation plus quoted heredoc body with phase command denied (child)' 2 pretool "$(cbp $'echo a \\\nb\ncat <<\'EOT\'\ncompas.sh phase t:p2\nEOT')" 'compas:'

# ---- Per-label quarantine marker (spec Requirement 5: Writing, Checking, Reset, Locking) ----
mk() { mkdir -p "$COMPAS_STATE_DIR/quarantine"; printf '%s' "{\"label\":\"$1\",\"session_id\":\"s1\",\"repo_root\":\"/x\",\"timestamp\":\"2026-12-01T00:00:00Z\"}" >"$COMPAS_STATE_DIR/quarantine/$1.json"; }
gate_seed
hook 'marker: strikes 3 dispatch denied' 2 pretool "$(mainagent logic opus "$(P t:k)")" 'compas:'
check 'marker: written for the label' test -f "$COMPAS_STATE_DIR/quarantine/t:k.json"
check 'marker: fields label, session_id, repo_root, timestamp' jq -e '.label == "t:k" and .session_id == "s1" and (.repo_root|type == "string") and (.timestamp|type == "string")' "$COMPAS_STATE_DIR/quarantine/t:k.json"
check 'marker: no marker for other labels' test ! -e "$COMPAS_STATE_DIR/quarantine/t:a.json"
ok_entry 'marker: entry is quarantine' s1 't:k' '.phase == "quarantine"'
gate_seed; rm -rf "$COMPAS_STATE_DIR/quarantine"; : >"$COMPAS_STATE_DIR/quarantine"; keep
hook 'marker: unwritable quarantine denies with exit 2' 2 pretool "$(mainagent logic opus "$(P t:k)")" 'compas:'
same 'marker: unwritable quarantine leaves state unchanged'
reset_dirs
cstate s2 "$(jq -nc --argjson k "$(E execute 0)" --argjson a "$(E execute 0)" '{"t:k":$k,"t:a":$a}')"
mk t:k
hook 'marker: new session denied for the marked label' 2 pretool "$(mainagent logic haiku "$(P t:k)" | jq -c '.session_id="s2"')" 'compas:'
hook 'marker: new session allowed for another label' 0 pretool "$(mainagent logic haiku "$(P t:a)" | jq -c '.session_id="s2"')"
rc 2 'marker: phase refused for the marked label in a new session' bash "$G" phase --session s2 t:k
rc 0 'marker: phase allowed for another label' bash "$G" phase --session s2 t:a
reset_dirs
cstate s1 "$(jq -nc --argjson k "$(E quarantine 3 '{"last_fail":{"class":"counted","open":false}}')" --argjson q "$(E quarantine 3)" '{"t:k":$k,"t:q":$q}')"
mk t:k; mk t:q
rc 0 'reset --track: removes that label marker' bash "$G" reset --session s1 --track t:k
check 'reset --track: marker removed' test ! -e "$COMPAS_STATE_DIR/quarantine/t:k.json"
check 'reset --track: other marker kept' test -f "$COMPAS_STATE_DIR/quarantine/t:q.json"
ok_entry 'reset --track: entry explore, strikes 0, flags false, FAIL null' s1 't:k' '.phase == "explore" and .strikes == 0 and .executed == false and .recon_pending == false and .plan_pending == false and .last_fail == null'
ok_entry 'reset --track: other entry untouched' s1 't:q' '.phase == "quarantine" and .strikes == 3'
reset_dirs
cstate s1 "$(jq -nc --argjson k "$(E quarantine 3)" --argjson q "$(E quarantine 3)" '{"t:k":$k,"t:q":$q}')"
mk t:k; mk t:q
rc 0 'reset: removes every session label marker' bash "$G" reset --session s1
check 'reset: marker t:k removed' test ! -e "$COMPAS_STATE_DIR/quarantine/t:k.json"
check 'reset: marker t:q removed' test ! -e "$COMPAS_STATE_DIR/quarantine/t:q.json"
ok_entry 'reset: t:k explore' s1 't:k' '.phase == "explore" and .strikes == 0'
ok_entry 'reset: t:q explore' s1 't:q' '.phase == "explore" and .strikes == 0'
reset_dirs
cstate s1 "$(jq -nc --argjson k "$(E quarantine 3)" '{"t:k":$k}')"
mkdir -p "$COMPAS_STATE_DIR/quarantine/t:k.json"; : >"$COMPAS_STATE_DIR/quarantine/t:k.json/keep"; keep
bash "$G" reset --session s1 --track t:k </dev/null >/dev/null 2>&1; rcx=$?
n=$((n+1)); [[ $rcx != 0 ]] || fail 'reset: failed marker removal exits non-zero'
same 'reset: failed marker removal leaves state untouched'
reset_dirs
seed lq1 "$(lgj '{"plan_phase":"t:m","phase":"quarantine","strikes":3}')"
hook 'marker: migrated quarantined label session-start' 0 session-start '{"session_id":"lq1"}'
check 'marker: migration writes the marker for a quarantined legacy label' test -f "$COMPAS_STATE_DIR/quarantine/t:m.json"
hook 'marker: migrated quarantined label denied at dispatch' 2 pretool "$(mainagent logic haiku "$(P t:m)" | jq -c '.session_id="lq1"')" 'compas:'
rc 2 'marker: migrated quarantined label phase refused' bash "$G" phase --session lq1 t:m
reset_dirs
seed lq2 "$(lgj '{"plan_phase":"bad label","phase":"quarantine","strikes":3}')"
hook 'marker: migrated quarantined legacy:<hex12> session-start' 0 session-start '{"session_id":"lq2"}'
k2=$(jq -r '.tracks | keys[0]' "$COMPAS_STATE_DIR/lq2.json" 2>/dev/null)
n=$((n+1)); [[ $k2 == legacy:* ]] || fail "legacy key: got [$k2]"
check 'marker: legacy key marker written' test -f "$COMPAS_STATE_DIR/quarantine/$k2.json"
hook 'marker: legacy key denied at dispatch' 2 pretool "$(mainagent logic haiku "$(P "$k2")" | jq -c '.session_id="lq2"')" 'compas:'
rc 2 'marker: legacy key phase refused' bash "$G" phase --session lq2 "$k2"
for sc in 3 1000000000; do
  reset_dirs
  seed "ms$sc" "$(lgj "{\"plan_phase\":\"t:m$sc\",\"phase\":\"execute\",\"strikes\":$sc}")"
  hook "migrated strikes $sc: session-start" 0 session-start "{\"session_id\":\"ms$sc\"}"
  hook "migrated strikes $sc: quarantined at next dispatch" 2 pretool "$(mainagent logic opus "$(P "t:m$sc")" | jq -c ".session_id=\"ms$sc\"")" 'compas:'
  check "migrated strikes $sc: marker written" test -f "$COMPAS_STATE_DIR/quarantine/t:m$sc.json"
  ok_entry "migrated strikes $sc: quarantine, last_fail null" "ms$sc" "t:m$sc" '.phase == "quarantine" and .last_fail == null'
done
reset_dirs
seed ms2 "$(lgj '{"plan_phase":"t:m2","phase":"execute","strikes":2}')"
hook 'migrated strikes 2: session-start' 0 session-start '{"session_id":"ms2"}'
hook 'migrated strikes 2: allowed at its ladder grade' 0 pretool "$(mainagent logic opus "$(P t:m2)" | jq -c '.session_id="ms2"')"
check 'migrated strikes 2: no marker' test ! -e "$COMPAS_STATE_DIR/quarantine/t:m2.json"
for lb in '.' '..'; do
  reset_dirs
  seed dl1 "$(lgj "{\"plan_phase\":\"$lb\",\"phase\":\"quarantine\",\"strikes\":3}")"
  hook "marker: legacy label [$lb] session-start" 0 session-start '{"session_id":"dl1"}'
  k=$(jq -r '.tracks | keys[0]' "$COMPAS_STATE_DIR/dl1.json" 2>/dev/null)
  n=$((n+1)); [[ $k == legacy:* ]] || fail "legacy label [$lb]: key [$k] is not legacy:<hex12>"
  check "marker: legacy label [$lb] marker under its legacy key" test -f "$COMPAS_STATE_DIR/quarantine/$k.json"
  check "marker: legacy label [$lb] writes no marker at its dot path" test ! -e "$COMPAS_STATE_DIR/quarantine/$lb.json"
done
reset_dirs
cstate s1 "$(jq -nc --argjson a "$(E execute 3)" --argjson b "$(E execute 3)" '{"...":$a,"a.b":$b}')"
hook 'marker: label ... dispatch denied' 2 pretool "$(mainagent logic opus "$(P '...')")" 'compas:'
hook 'marker: label a.b dispatch denied' 2 pretool "$(mainagent logic opus "$(P a.b)")" 'compas:'
check 'marker: label ... uses ....json' test -f "$COMPAS_STATE_DIR/quarantine/....json"
check 'marker: label a.b uses a.b.json' test -f "$COMPAS_STATE_DIR/quarantine/a.b.json"
reset_dirs
hook 'marker: rejected label . denied with no marker' 2 pretool "$(mainagent logic opus "$(P .)")" 'compas:'
check 'marker: no marker file for label .' test ! -e "$COMPAS_STATE_DIR/quarantine/..json"
check 'marker: no marker file for label ..' test ! -e "$COMPAS_STATE_DIR/quarantine/...json"

# ---- Learning FAILs and deferred quarantine (spec Requirements 5 and 13; plan Phase 3 learning task) ----
# LRN NAME RC ARGS...: learning CLI with --session s1, no stdin. Stdout and stderr are kept in scratch files.
LRN() { local name=$1 exp=$2 got; shift 2; bash "$G" learning --session s1 "$@" </dev/null >"$T/scratch/lo" 2>"$T/scratch/le"; got=$?; n=$((n+1)); [[ $got == "$exp" ]] || fail "$name expected rc=$exp got=$got: $(cat "$T/scratch/le")"; }
# FAILG NAME: Teacher FAIL stop on t:g (transcript labelled t:g). PG NAME RC MODEL [MSG]: logic dispatch on t:g.
FAILG() { hook "$1" 0 subagent-stop "$(stp action $'x\nVERDICT: FAIL' "$(LT g)")"; }
PG() { hook "$1" "$2" pretool "$(mainagent logic "$3" "$(P t:g)")" "${@:4}"; }
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 2)" '{"t:g":$g}')"
FAILG 'counted FAIL: strike, execute, open counted FAIL, no marker'
ok_entry 'counted FAIL entry' s1 't:g' '.phase == "execute" and .strikes == 3 and .executed == false and .last_fail.class == "counted" and .last_fail.open == true'
check 'counted FAIL: no marker at the stop' test ! -e "$COMPAS_STATE_DIR/quarantine/t:g.json"
PG 'third FAIL, dispatch with no learning call: denied' 2 opus 'compas:'
check 'third FAIL, no learning: marker written at dispatch' test -f "$COMPAS_STATE_DIR/quarantine/t:g.json"
ok_entry 'third FAIL, no learning: quarantine, FAIL closed' s1 't:g' '.phase == "quarantine" and .strikes == 3 and .last_fail.open == false'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 2)" '{"t:g":$g}')"
FAILG 'third FAIL before learning'
LRN 'third FAIL then learning: exit 0' 0 t:g
ok_entry 'learning: strikes 2, class learning, open' s1 't:g' '.phase == "execute" and .strikes == 2 and .last_fail == {"class":"learning","open":true}'
PG 'third FAIL, learning, dispatch: allowed at the same grade (opus)' 0 opus
check 'third FAIL, learning, dispatch: no marker' test ! -e "$COMPAS_STATE_DIR/quarantine/t:g.json"
ok_entry 'third FAIL, learning, dispatch: FAIL closed, strikes 2' s1 't:g' '.last_fail.open == false and .strikes == 2'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 3 '{"last_fail":{"class":"counted","open":false}}')" '{"t:g":$g}')"
PG 'strikes-only: strikes 3 with closed FAIL is quarantined' 2 opus 'compas:'
check 'strikes-only: marker written (closed FAIL)' test -f "$COMPAS_STATE_DIR/quarantine/t:g.json"
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 3)" '{"t:g":$g}')"
PG 'strikes-only: strikes 3 with null FAIL is quarantined' 2 opus 'compas:'
check 'strikes-only: marker written (null FAIL)' test -f "$COMPAS_STATE_DIR/quarantine/t:g.json"
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 3)" '{"t:g":$g}')"
FAILG 'migrated grade at 3: FAIL stop'
ok_entry 'migrated FAIL: strikes 4, execute, no marker' s1 't:g' '.phase == "execute" and .strikes == 4'
check 'migrated FAIL: no marker at the stop' test ! -e "$COMPAS_STATE_DIR/quarantine/t:g.json"
LRN 'migrated FAIL then learning: exit 0' 0 t:g
ok_entry 'migrated learning: strikes 3, class learning' s1 't:g' '.strikes == 3 and .last_fail == {"class":"learning","open":true}'
PG 'migrated learning: next dispatch quarantined and denied' 2 opus 'compas:'
check 'migrated learning: marker written at dispatch' test -f "$COMPAS_STATE_DIR/quarantine/t:g.json"
ok_entry 'migrated learning: quarantine, FAIL closed' s1 't:g' '.phase == "quarantine" and .last_fail.open == false'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 3 '{"last_fail":{"class":"learning","open":true}}')" '{"t:g":$g}')"
PG 'hand-edited strikes 3 with open learning FAIL: quarantined' 2 opus 'compas:'
check 'hand-edited: marker written' test -f "$COMPAS_STATE_DIR/quarantine/t:g.json"
ok_entry 'hand-edited: quarantine, FAIL closed' s1 't:g' '.phase == "quarantine" and .last_fail.open == false'
for p in 1 2 3; do
  reset_dirs
  cstate s1 "$(jq -nc --argjson g "$(E grade $((p-1)))" '{"t:g":$g}')"
  FAILG "reversal from $p: FAIL recorded"
  LRN "reversal from $p: learning exit 0" 0 t:g
  ok_entry "reversal from $p: strikes $((p-1)), class learning, open" s1 't:g' ".strikes == $((p-1)) and .last_fail == {\"class\":\"learning\",\"open\":true}"
  n=$((n+1)); grep -qw -- "$((p-1))" "$T/scratch/lo" || fail "reversal from $p: new count $((p-1)) not printed"
done
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 1)" '{"t:g":$g}')"
FAILG 'reversal ladder: FAIL'
LRN 'reversal ladder: learning' 0 t:g
PG 'reversal ladder: haiku denied at strikes 1' 2 haiku 'compas:'
PG 'reversal ladder: sonnet allowed at strikes 1 (same grade as before FAIL)' 0 sonnet
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 1)" '{"t:g":$g}')"
FAILG 'idempotent: FAIL'
LRN 'idempotent: first learning' 0 t:g
keep
LRN 'idempotent: repeat learning exit 0' 0 t:g
same 'idempotent: repeat changes nothing'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 0 '{"last_fail":{"class":"counted","open":true}}')" '{"t:g":$g}')"
LRN 'floor 0: learning exit 0' 0 t:g
ok_entry 'floor 0: strikes stays 0, class learning' s1 't:g' '.strikes == 0 and .last_fail == {"class":"learning","open":true}'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 0)" '{"t:g":$g}')"
keep
LRN 'no open FAIL (fresh entry): exit 1' 1 t:g
same 'no open FAIL (fresh entry): no change'
n=$((n+1)); [[ -s $T/scratch/le ]] || fail 'no open FAIL: no note on stderr'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 1)" '{"t:g":$g}')"
hook 'no open FAIL: PASS stop' 0 subagent-stop "$(stp action $'VERDICT: PASS' "$(LT g)")"
ok_entry 'no open FAIL: PASS sets last_fail null' s1 't:g' '.phase == "done" and .last_fail == null'
keep
LRN 'no open FAIL (after PASS): exit 1' 1 t:g
same 'no open FAIL (after PASS): no change'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 0 '{"last_fail":{"class":"counted","open":true}}')" '{"t:g":$g}')"
PG 'no open FAIL: allowed dispatch at strikes 0 closes the FAIL' 0 haiku
keep
LRN 'no open FAIL (after the next dispatch closed it): exit 1' 1 t:g
same 'no open FAIL (after the next dispatch): no change'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 2)" '{"t:g":$g}')"
FAILG 'after marker: FAIL'
PG 'after marker: third FAIL dispatch denied, marker written' 2 opus 'compas:'
rc 2 'after marker: phase refused while marker exists' bash "$G" phase --session s1 t:g
keep; cp "$COMPAS_STATE_DIR/quarantine/t:g.json" "$T/scratch/mk.before"
LRN 'after marker: learning exit 1' 1 t:g
same 'after marker: state unchanged'
n=$((n+1)); cmp -s "$T/scratch/mk.before" "$COMPAS_STATE_DIR/quarantine/t:g.json" || fail 'after marker: marker changed'
n=$((n+1)); grep -qi reset "$T/scratch/lo" "$T/scratch/le" || fail 'after marker: no human reset note'
LRN 'after marker: repeat learning exit 1' 1 t:g
same 'after marker: repeat changes nothing'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 3 '{"last_fail":{"class":"counted","open":true}}')" '{"t:g":$g}')"
mk t:g; keep
LRN 'marker and open counted FAIL: exit 1' 1 t:g
same 'marker and open counted FAIL: no change'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E execute 3 '{"last_fail":{"class":"learning","open":true}}')" '{"t:g":$g}')"
mk t:g; keep
LRN 'marker and open learning FAIL: exit 1' 1 t:g
same 'marker and open learning FAIL: no change'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E quarantine 3 '{"last_fail":{"class":"counted","open":false}}')" '{"t:g":$g}')"
mk t:g
rc 0 'reset clears the FAIL and lifts the quarantine' bash "$G" reset --session s1 --track t:g
ok_entry 'reset: last_fail null' s1 't:g' '.last_fail == null and .phase == "explore"'
reset_dirs
mkdir -p "$T/scratch/learned"; printf 'Finding: new lesson\n' >"$T/scratch/LEARNED.md"
cstate s1 "$(jq -nc --argjson g "$(E grade 2)" '{"t:g":$g}')"
FAILG 'LEARNED.md present: FAIL'; jq -S . "$COMPAS_STATE_DIR/s1.json" >"$T/scratch/fa"
rm -f "$T/scratch/LEARNED.md"
cstate s1 "$(jq -nc --argjson g "$(E grade 2)" '{"t:g":$g}')"
FAILG 'LEARNED.md absent: FAIL'; jq -S . "$COMPAS_STATE_DIR/s1.json" >"$T/scratch/fb"
n=$((n+1)); cmp -s "$T/scratch/fa" "$T/scratch/fb" || fail 'mixed findings: FAIL outcome depends on LEARNED.md (compas must not read it)'
reset_dirs
cstate s1 "$(jq -nc --argjson g "$(E grade 2)" '{"t:g":$g}')"
FAILG 'invalid-label setup'
keep
LRN 'invalid label a/b: exit 1' 1 'a/b'
same 'invalid label: no change'
LRN 'unknown label zz: exit 1' 1 zz
same 'unknown label: no change'
rc 2 'learning: no session id exits 2' env -u CLAUDE_SESSION_ID bash "$G" learning t:g
reset_dirs
cstate s1 "$(jq -nc --argjson a "$(E execute 2 '{"last_fail":{"class":"counted","open":true}}')" --argjson b "$(E execute 2 '{"last_fail":{"class":"counted","open":true}}')" '{"t:a":$a,"t:b":$b}')"
LRN 'other label: learning t:a exit 0' 0 t:a
ok_entry 'other label: t:b untouched' s1 't:b' '.strikes == 2 and .last_fail == {"class":"counted","open":true}'
ok_entry 'other label: t:a reversed' s1 't:a' '.strikes == 1 and .last_fail == {"class":"learning","open":true}'
reset_dirs
cstate s1 "$(jq -nc --argjson a "$(E execute 3 '{"last_fail":{"class":"counted","open":true}}')" --argjson b "$(E execute 1)" '{"t:a":$a,"t:b":$b}')"
hook 'other label: t:a quarantined at dispatch' 2 pretool "$(mainagent logic opus "$(P t:a)")" 'compas:'
hook 'other label: t:b dispatch unaffected' 0 pretool "$(mainagent logic sonnet "$(P t:b)")"
check 'other label: no t:b marker' test ! -e "$COMPAS_STATE_DIR/quarantine/t:b.json"

# ---- Session-id precedence matrix for phase, reset and learning (spec Requirement 8 CLI) ----
# Ids fl (--session), env1 (CLAUDE_SESSION_ID) and abc (stdin) are each seeded with the same open-FAIL entry t:p1.
# Only the winning id may change, and only as the subcommand does; the other seeded ids must stay byte-identical.
MXIDS='fl env1 abc'
sseed() { jq -nc --arg s "$1" '{session_id:$s, repo_tier:"unknown", tracks:{"t:p1":{phase:"execute", explored:true, planned:true, executed:true, strikes:2, recon_pending:true, plan_pending:true, last_fail:{class:"counted", open:true}}}}' >"$COMPAS_STATE_DIR/$1.json"; }
mxseed() { reset_dirs; mkdir -p "$COMPAS_STATE_DIR"; local s; for s in $MXIDS; do sseed "$s"; cp "$COMPAS_STATE_DIR/$s.json" "$T/scratch/seed-$s"; done; }
put() { printf '%s' "$1" >"$T/scratch/in"; }
mxgo() { "$@" >"$T/scratch/out" 2>"$T/scratch/err" <"$T/scratch/in"; MXRC=$?; }
# mxchanged SUB SID: the entry t:p1 of SID shows the effect of SUB (phase clears recon_pending, reset moves to explore, learning reverses one strike).
mxchanged() { local f="$COMPAS_STATE_DIR/$2.json"; case $1 in
  phase) jq -e '.tracks["t:p1"].recon_pending == false' "$f" ;;
  reset) jq -e '.tracks["t:p1"].phase == "explore"' "$f" ;;
  learning) jq -e '.tracks["t:p1"].strikes == 1' "$f" ;;
esac >/dev/null 2>&1; }
# mxchk NAME SUB WANT_RC WINNER [ERE]: MXRC is WANT_RC; stderr matches ERE when given; WINNER (- for none) changed on rc 0;
# every other seeded id is byte-identical to its seed copy.
mxchk() {
  local name=$1 sub=$2 want=$3 win=$4 ere=${5-} s
  n=$((n+1)); [[ $MXRC == "$want" ]] || fail "$name expected rc=$want got=$MXRC: $(cat "$T/scratch/err")"
  if [[ -n $ere ]]; then n=$((n+1)); grep -qE -- "$ere" "$T/scratch/err" || fail "$name: stderr does not match [$ere]: $(cat "$T/scratch/err")"; fi
  for s in $MXIDS; do
    n=$((n+1))
    if [[ $s == "$win" && $want == 0 ]]; then mxchanged "$sub" "$s" || fail "$name: winner $s not changed by $sub"
    else cmp -s "$T/scratch/seed-$s" "$COMPAS_STATE_DIR/$s.json" || fail "$name: $s changed"; fi
  done
}
for sub in phase reset learning; do
  la=(t:p1); [[ $sub == reset ]] && la=(--track t:p1)
  mxseed; put '{"session_id":"abc"}'; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" --session fl "${la[@]}"
  mxchk "$sub: --session beats stdin id and env" "$sub" 0 fl
  mxseed; put ''; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" --session fl "${la[@]}"
  mxchk "$sub: --session beats env with empty stdin" "$sub" 0 fl
  mxseed; put '{"session_id":"abc"}'; mxgo env -u CLAUDE_SESSION_ID bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: stdin id with env unset" "$sub" 0 abc
  mxseed; put '{"session_id":"abc"}'; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: non-empty stdin id beats env" "$sub" 0 abc
  mxseed; put '{}'; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: stdin {} does not fall back to env" "$sub" 2 - 'session id'
  mxseed; put '{"session_id":5}'; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: non-string stdin session_id does not fall back to env" "$sub" 2 - 'session id'
  mxseed; put 'not json'; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: non-JSON stdin does not fall back to env" "$sub" 2 - 'session id'
  mxseed; put ''; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: empty stdin uses env" "$sub" 0 env1
  mxseed; put $' \n\t '; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: whitespace-only stdin uses env" "$sub" 0 env1
  mxseed; put ''; mxgo env -u CLAUDE_SESSION_ID bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: no source exits 2" "$sub" 2 - 'session id'
  mxseed; put ''; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" --session 'bad/id' "${la[@]}"
  mxchk "$sub: invalid --session beats valid env" "$sub" 2 - 'session id'
  mxseed; put '{"session_id":"../x"}'; mxgo env -u CLAUDE_SESSION_ID bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: invalid stdin id exits 2" "$sub" 2 - 'session id'
  mxseed; put '{"session_id":"abc"} garbage'; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: trailing data after stdin object (env set) exits 2" "$sub" 2 - 'session id'
  mxseed; put '{"session_id":"abc"} garbage'; mxgo env -u CLAUDE_SESSION_ID bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: trailing data after stdin object (env unset) exits 2" "$sub" 2 - 'session id'
  mxseed; put '{"session_id":"abc"}{"session_id":"abc"}'; mxgo env CLAUDE_SESSION_ID=env1 bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: concatenated second object (env set) exits 2" "$sub" 2 - 'session id'
  mxseed; put '{"session_id":"abc"}{"session_id":"abc"}'; mxgo env -u CLAUDE_SESSION_ID bash "$G" "$sub" "${la[@]}"
  mxchk "$sub: concatenated second object (env unset) exits 2" "$sub" 2 - 'session id'
done

# ---- Coordinator follow-up (Teacher learning FAIL, findings F1-F5): each finding has its own case, added after the fix's
# failing test. lockheld LABEL SECONDS: holds quarantine/LABEL.lock in the background for SECONDS; returns once it is held.
lockheld() {
  local lk=$COMPAS_STATE_DIR/quarantine/$1.lock _
  mkdir -p "$COMPAS_STATE_DIR/quarantine"
  flock -x "$lk" -c "sleep $2" &
  LHP=$!
  for _ in $(seq 300); do flock -n "$lk" true 2>/dev/null || return 0; sleep 0.02; done
  return 1
}
# lockfree LABEL: waits (bounded) until nothing holds quarantine/LABEL.lock, so a timed-out child cannot leak a lock.
lockfree() {
  local lk=$COMPAS_STATE_DIR/quarantine/$1.lock _
  for _ in $(seq 300); do flock -n "$lk" true 2>/dev/null && return 0; sleep 0.02; done
  return 1
}

# F1 (spec Requirement 5, Locking): the quarantine marker check runs under the label lock. A dispatch or phase naming a
# label whose lock another process holds must wait for it (timeout 124), not decide on the unlocked state.
gate_seed
lockheld t:a 3 || fail 'F1: could not hold the t:a label lock'
pl=$(mainagent logic haiku "$(P t:a)")
printf '%s' "$pl" | timeout 1 bash "$G" pretool >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 124 ]] || fail "F1: main dispatch decided without waiting for the t:a label lock (rc=$got)"
wait "$LHP"; lockfree t:a || fail 'F1: t:a label lock still held after the holder exited'
gate_seed
lockheld t:a 3 || fail 'F1: could not hold the t:a label lock (phase)'
timeout 1 bash "$G" phase --session s1 t:a </dev/null >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 124 ]] || fail "F1: phase changed an entry without waiting for the t:a label lock (rc=$got)"
wait "$LHP"; lockfree t:a || fail 'F1: t:a label lock (phase) still held after the holder exited'

# F2 (spec Requirement 8): a hook call takes its session id from stdin only. Empty stdin with CLAUDE_SESSION_ID set is a
# bad payload (exit 2), never an env fallback. The env fallback stays for CLI calls (see the matrix above).
for hs in pretool subagent-stop session-start; do
  rc 2 "F2: $hs with empty stdin ignores CLAUDE_SESSION_ID" env CLAUDE_SESSION_ID=s1 bash "$G" "$hs"
  check "F2: $hs empty stdin names the bad payload" grep -q 'bad payload' "$T/scratch/err"
done

# F3 (spec Requirement 3): a track whose label is a sentinel word is a valid marker. The denial sentinel must never
# collide with a valid label, so each of these names an entry in execute and is allowed for haiku at strikes 0.
for w in invalid none ok unknown; do
  cstate s1 "$(jq -nc --arg w "$w" --argjson a "$(E execute 0)" '{($w): $a}')"
  hook "F3: track named $w is allowed" 0 pretool "$(mainagent logic haiku "$(P "$w")")"
done

# F5 (spec Requirement 5, Locking; reset): an absent label with a marker left for it loses the marker and gains no entry.
cstate s1 "$(jq -nc --argjson a "$(E execute 0)" '{"t:a":$a}')"
mkdir -p "$COMPAS_STATE_DIR/quarantine"; printf '{}' >"$COMPAS_STATE_DIR/quarantine/t:zq.json"
rc 0 'F5: reset --track of an absent label with a marker succeeds' bash "$G" reset --session s1 --track t:zq
check 'F5: marker for the absent label removed' test ! -e "$COMPAS_STATE_DIR/quarantine/t:zq.json"
ok_state 'F5: absent-label reset creates no entry' s1 '.tracks | has("t:zq") | not'
rc 2 'F5: reset --track of an absent label without a marker still denied' bash "$G" reset --session s1 --track t:zr

# F5 (Locking, reset all): every label lock is held until the state save, not only the last one taken. Reset takes t:a
# then blocks on t:b (held by the test); while it waits, t:a must still be locked.
cstate s1 "$(jq -nc --argjson a "$(E execute 0)" --argjson b "$(E execute 1)" '{"t:a":$a,"t:b":$b}')"
lockheld t:b 4 || fail 'F5: could not hold the t:b label lock'
HB=$LHP
bash "$G" reset --session s1 </dev/null >"$T/scratch/out" 2>"$T/scratch/err" & RP=$!
blocked=
for _ in $(seq 300); do
  for c in $(pgrep -P "$RP" 2>/dev/null); do
    find "/proc/$c/fd" -lname '*/quarantine/t:b.lock' 2>/dev/null | grep -q . && blocked=1
  done
  [[ -n $blocked ]] && break
  sleep 0.02
done
n=$((n+1)); [[ -n $blocked ]] || fail 'F5: reset all never reached a wait on the t:b label lock'
n=$((n+1)); flock -n "$COMPAS_STATE_DIR/quarantine/t:a.lock" true 2>/dev/null && fail 'F5: reset all released t:a while waiting for t:b'
wait "$HB"; wait "$RP"; got=$?
n=$((n+1)); [[ $got == 0 ]] || fail "F5: reset all failed after t:b was released (rc=$got)"
ok_entry 'F5: reset all resets t:a after the wait' s1 't:a' '.phase == "explore" and .strikes == 0'
ok_entry 'F5: reset all resets t:b after the wait' s1 't:b' '.phase == "explore" and .strikes == 0'
lockfree t:a || fail 'F5: t:a label lock still held after reset all exited'
lockfree t:b || fail 'F5: t:b label lock still held after reset all exited'

# ---- Re-gate follow-up (Teacher counted strike 1/3): P = phase race with quarantine/ absent, D = multi-label lock order,
# H = strict hook stdin (NUL bytes, --session and empty stdin). Each case was added failing before its fix.
# dirhold SECONDS: holds an exclusive flock on the state directory (the guard every label-lock user takes first) in the background.
dirhold() {
  flock -x "$COMPAS_STATE_DIR" -c "sleep $1" &
  DHP=$!
  for _ in $(seq 300); do flock -n "$COMPAS_STATE_DIR" true 2>/dev/null || return 0; sleep 0.02; done
  return 1
}
# dirfree: waits (bounded) until nothing holds the state directory lock.
dirfree() {
  for _ in $(seq 300); do flock -n "$COMPAS_STATE_DIR" true 2>/dev/null && return 0; sleep 0.02; done
  return 1
}

# P (spec Requirement 5, Locking): phase and main dispatch decide on the marker under the shared lock also when quarantine/
# does not exist yet. A holder of that lock makes them wait (rc 124), and phase still never creates quarantine/.
gate_seed
check 'P: precondition quarantine/ absent' test ! -e "$COMPAS_STATE_DIR/quarantine"
dirhold 3 || fail 'P: could not hold the state directory lock'
timeout 1 bash "$G" phase --session s1 t:a </dev/null >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 124 ]] || fail "P: phase with quarantine/ absent did not wait for the held lock (rc=$got)"
wait "$DHP"; dirfree || fail 'P: state directory lock still held after the holder exited'
gate_seed
dirhold 3 || fail 'P: could not hold the state directory lock (dispatch)'
printf '%s' "$(mainagent logic haiku "$(P t:a)")" | timeout 1 bash "$G" pretool >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 124 ]] || fail "P: main dispatch with quarantine/ absent did not wait for the held lock (rc=$got)"
wait "$DHP"; dirfree || fail 'P: state directory lock still held after the dispatch holder exited'

# D (spec Requirement 5, Locking): several label locks are taken in sorted label order. Two sessions that name the same
# labels in opposite insertion order must both finish (timeouts make a deadlock a failure, not a hang).
for k in 1 2 3; do
  reset_dirs
  cstate s1 "$(jq -nc --argjson a "$(E execute 0)" --argjson b "$(E execute 1)" '{"t:a":$a,"t:b":$b}')"
  cstate s2 "$(jq -nc --argjson a "$(E execute 0)" --argjson b "$(E execute 1)" '{"t:b":$b,"t:a":$a}')"
  timeout 10 bash "$G" reset --session s1 </dev/null >/dev/null 2>&1 & p1=$!
  timeout 10 bash "$G" reset --session s2 </dev/null >/dev/null 2>&1 & p2=$!
  wait "$p1"; r1=$?; wait "$p2"; r2=$?
  n=$((n+1)); [[ $r1 == 0 && $r2 == 0 ]] || fail "D: opposite-order multi-label resets did not both complete (rc=$r1,$r2)"
done

# H (spec Requirement 8, strict hook input): a NUL byte is never stripped before validation; a hook call never takes its id
# from --session or from the environment; empty stdin is a bad payload.
for hs in pretool subagent-stop session-start; do
  printf '{"session_id":"s1"}\0' >"$T/scratch/nul.in"
  bash "$G" "$hs" <"$T/scratch/nul.in" >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
  n=$((n+1)); [[ $got == 2 ]] || fail "H: $hs: valid JSON followed by NUL expected rc=2 got=$got"
  check "H: $hs valid JSON plus NUL names bad payload" grep -q 'bad payload' "$T/scratch/err"
  printf 'not json\0' >"$T/scratch/nul.in"
  bash "$G" "$hs" <"$T/scratch/nul.in" >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
  n=$((n+1)); [[ $got == 2 ]] || fail "H: $hs: malformed JSON followed by NUL expected rc=2 got=$got"
  printf ' \0 ' >"$T/scratch/nul.in"
  bash "$G" "$hs" <"$T/scratch/nul.in" >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
  n=$((n+1)); [[ $got == 2 ]] || fail "H: $hs: whitespace with NUL expected rc=2 got=$got"
  rc 2 "H: $hs empty stdin with --session refused" bash "$G" "$hs" --session s1
  check "H: $hs --session with empty stdin names bad payload" grep -q 'bad payload' "$T/scratch/err"
done

# ---- Re-gate 3 (learning FAIL, three findings): M = migrate then reset (no label lock taken twice), E = escaped NUL in
# any string of the payload, S = exactly one stderr line for NUL input. Each case was added failing before its fix.
# M: ensure_state imports a legacy entry under its label lock; reset in the same process must reuse that lock, both without
# --track (every label) and with --track, for a valid label, a legacy:<hex12> label and legacy:default.
for pair in '{"plan_phase":"t:mig","strikes":2}|t:mig' '{"plan_phase":"bad label!","strikes":2}|'"$(hk 'bad label!')" '{"strikes":2}|legacy:default'; do
  mj=${pair%|*}; key=${pair##*|}
  for mode in all track; do
    reset_dirs; seed s1 "$(lgj "$mj")"
    if [[ $mode == track ]]; then set -- --track "$key"; else set --; fi
    timeout 5 bash "$G" reset --session s1 "$@" </dev/null >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
    n=$((n+1)); [[ $got == 0 ]] || fail "M: migrate then reset ($mode) [$mj] rc=$got: $(cat "$T/scratch/err")"
    check "M: migrate then reset ($mode) [$mj] resets the imported entry" jq -e '.tracks | length == 1 and all(.phase == "explore" and .strikes == 0)' "$COMPAS_STATE_DIR/s1.json"
    check "M: migrate then reset ($mode) [$mj] writes one stderr-free result" test "$(wc -l <"$T/scratch/err")" = 0
  done
done

# E: an escaped NUL (JSON \u0000) decodes to a NUL inside a string. Bash would drop it (the id would silently become s1), so
# any decoded NUL in the payload is refused before any field is extracted, with exactly one stderr line.
for hs in pretool subagent-stop session-start; do
  for pl in '{"session_id":"s\u00001","tool_name":"Unknown"}' '{"session_id":"s1","tool_name":"Bash\u0000x","tool_input":{"command":"true"}}' '{"session_id":"s1","transcript_path":"/t\u0000x"}' '{"session_id":"s1","cwd":"/tmp\u0000"}' '{"session_id":"s1","tool_input":{"command":"a\u0000b"}}'; do
    # subagent-stop reads its transcript from agent_transcript_path (committed NUL cases: no verdict, rc 0), so the generic
    # transcript_path field applies to pretool and session-start only.
    [[ $hs == subagent-stop && $pl == *'"transcript_path"'* ]] && continue
    printf '%s' "$pl" >"$T/scratch/esc.in"
    bash "$G" "$hs" <"$T/scratch/esc.in" >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
    n=$((n+1)); [[ $got == 2 ]] || fail "E: $hs escaped NUL [$pl] expected rc=2 got=$got"
    check "E: $hs escaped NUL [$pl] names bad payload" grep -q '^compas: bad payload' "$T/scratch/err"
    check "E: $hs escaped NUL [$pl] exactly one stderr line" test "$(wc -l <"$T/scratch/err")" = 1
  done
done
reset_dirs
printf '%s' '{"session_id":"s\u00001"}' >"$T/scratch/esc.in"
env -u CLAUDE_SESSION_ID bash "$G" reset <"$T/scratch/esc.in" >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 2 ]] || fail "E: CLI reset escaped NUL session_id expected rc=2 got=$got"
check "E: CLI reset escaped NUL session_id names bad payload" grep -q '^compas: bad payload' "$T/scratch/err"
check "E: CLI reset escaped NUL session_id wrote no state for s1" test ! -e "$COMPAS_STATE_DIR/s1.json"

# S (spec Requirement 8): raw NUL input is refused with exactly one stderr line; bash must not warn about the NUL inside a
# command substitution first.
for hs in pretool subagent-stop session-start; do
  printf '{"session_id":"s1"}\0' >"$T/scratch/nul.in"
  bash "$G" "$hs" <"$T/scratch/nul.in" >"$T/scratch/out" 2>"$T/scratch/err"
  check "S: $hs raw NUL: exactly one stderr line" test "$(wc -l <"$T/scratch/err")" = 1
  check "S: $hs raw NUL: the one line is a bad payload denial" grep -q '^compas: bad payload' "$T/scratch/err"
done
printf '{"session_id":"s1"}\0' >"$T/scratch/nul.in"
env -u CLAUDE_SESSION_ID bash "$G" reset <"$T/scratch/nul.in" >"$T/scratch/out" 2>"$T/scratch/err"
check "S: CLI raw NUL: exactly one stderr line" test "$(wc -l <"$T/scratch/err")" = 1

# ---- Re-gate 4 (learning FAIL): a last_assistant_message carrying a decoded NUL is never a verdict source. The NUL exemption
# in the payload check keeps the committed fail-closed cases at rc 0; it must not let the message decide. vtraw NAME
# MESSAGE_BODY TRANSCRIPT WANT: MESSAGE_BODY is raw JSON string content (\u0000 and \n are JSON escapes). WANT as in vt.
vtraw() {
  local ph st pl
  case $4 in done) ph=done st=0 ;; fail) ph=execute st=1 ;; same) ph=grade st=0 ;; esac
  seed_vt
  pl=$(printf '{"session_id":"s1","cwd":"%s","agent_type":"action","last_assistant_message":"%s","agent_transcript_path":"%s"}' "$T/scratch" "$2" "$3")
  hook "verdict raw $1" 0 subagent-stop "$pl"
  ok_entry "verdict raw $1" s1 't:a' ".phase == \"$ph\" and .strikes == $st"
  ok_entry "verdict raw $1 other track" s1 't:b' '.phase == "execute" and .strikes == 1 and .executed == false'
}
# Without a valid handback (V-nohb: labelled, text only): the NUL message decides nothing.
vtraw 'NUL in earlier line, final PASS, no handback' 'broken\u0000\nVERDICT: PASS' "$TR/V-nohb.jsonl" same
vtraw 'NUL in earlier line, final FAIL, no handback: no strike' 'broken\u0000\nVERDICT: FAIL' "$TR/V-nohb.jsonl" same
vtraw 'NUL in final line PASS, no handback' 'notes\nVERDICT: PASS\u0000' "$TR/V-nohb.jsonl" same
vtraw 'NUL in final line FAIL, no handback: no strike' 'notes\nVERDICT: FAIL\u0000' "$TR/V-nohb.jsonl" same
vtraw 'NUL only, PASS line, no handback' 'VERDICT: PASS\u0000' "$TR/V-nohb.jsonl" same
# With a valid handback: the handback decides, whatever the NUL message says.
vtraw 'NUL in earlier line, final PASS, PASS handback' 'broken\u0000\nVERDICT: PASS' "$TR/V-pass.jsonl" done
vtraw 'NUL in earlier line, final PASS, FAIL handback' 'broken\u0000\nVERDICT: PASS' "$TR/V-fail.jsonl" fail
vtraw 'NUL in earlier line, final FAIL, PASS handback' 'broken\u0000\nVERDICT: FAIL' "$TR/V-pass.jsonl" done
vtraw 'NUL in earlier line, final FAIL, FAIL handback' 'broken\u0000\nVERDICT: FAIL' "$TR/V-fail.jsonl" fail
vtraw 'NUL in final line PASS, PASS handback' 'notes\nVERDICT: PASS\u0000' "$TR/V-pass.jsonl" done
vtraw 'NUL in final line FAIL, FAIL handback' 'notes\nVERDICT: FAIL\u0000' "$TR/V-fail.jsonl" fail
# The committed fail-closed NUL cases (rc 0, no change) are unchanged by these: the same message with no NUL still decides.
vt 'clean message PASS still decides (no NUL)' 'VERDICT: PASS' "$TR/V-nohb.jsonl" done

# ---- Re-gate 5: every state combination of the quarantine trigger. A seeded entry in phase quarantine with strikes >= 3 and
# no marker is denied AND gets its marker (spec Requirement 5: the marker is written whenever strikes >= 3), so a new
# session cannot recreate the label. Each combination is seeded directly, not reached by a transition.
dq_s1() { printf '%s' "$(mainagent logic haiku "$(P t:q)")" | bash "$G" pretool >"$T/scratch/out" 2>"$T/scratch/err"; }
dq_s2() { printf '%s' "$(mainagent logic haiku "$(P t:q)" | jq -c '.session_id = "s2"')" | bash "$G" pretool >"$T/scratch/out" 2>"$T/scratch/err"; }
for st in 3 5; do
  reset_dirs
  cstate s1 "$(jq -nc --argjson q "$(E quarantine "$st")" --argjson a "$(E execute 0)" '{"t:q":$q,"t:a":$a}')"
  dq_s1; got=$?
  n=$((n+1)); [[ $got == 2 ]] || fail "Q: quarantine phase, strikes $st, no marker: dispatch expected rc=2 got=$got"
  check "Q: quarantine phase, strikes $st, no marker: marker written" test -e "$COMPAS_STATE_DIR/quarantine/t:q.json"
  ok_entry "Q: quarantine phase, strikes $st, no marker: entry kept quarantined" s1 't:q' ".phase == \"quarantine\" and .strikes == $st"
  check "Q: quarantine phase, strikes $st: marker names the session that wrote it" jq -e '.session_id == "s1" and .label == "t:q"' "$COMPAS_STATE_DIR/quarantine/t:q.json"
  cstate s2 "$(jq -nc --argjson q "$(E execute 0)" '{"t:q":$q}')"
  dq_s2; got=$?
  n=$((n+1)); [[ $got == 2 ]] || fail "Q: new session after strikes $st quarantine: dispatch of t:q expected rc=2 got=$got"
  rc 2 "Q: new session after strikes $st quarantine: phase t:q refused" bash "$G" phase --session s2 t:q
done

# Quarantine phase with its marker already present: denied, the marker is not rewritten.
reset_dirs
cstate s1 "$(jq -nc --argjson q "$(E quarantine 3)" '{"t:q":$q}')"
mkdir -p "$COMPAS_STATE_DIR/quarantine"; printf 'MARK' >"$COMPAS_STATE_DIR/quarantine/t:q.json"
dq_s1; got=$?
n=$((n+1)); [[ $got == 2 ]] || fail "Q: quarantine phase with marker present: dispatch expected rc=2 got=$got"
check "Q: quarantine phase with marker present: marker unchanged" test "$(cat "$COMPAS_STATE_DIR/quarantine/t:q.json")" = MARK

# Unwritable marker directory: the marker write fails, so the dispatch exits 2 and the state is unchanged (no marker).
# The label lock file is created first so that only the marker write (a temp file in quarantine/) can fail.
reset_dirs
cstate s1 "$(jq -nc --argjson q "$(E quarantine 3)" --argjson a "$(E execute 0)" '{"t:q":$q,"t:a":$a}')"
mkdir -p "$COMPAS_STATE_DIR/quarantine"; : >"$COMPAS_STATE_DIR/quarantine/t:q.lock"
keep; chmod 500 "$COMPAS_STATE_DIR/quarantine"
dq_s1; got=$?
chmod 700 "$COMPAS_STATE_DIR/quarantine"
n=$((n+1)); [[ $got == 2 ]] || fail "Q: unwritable marker directory: dispatch expected rc=2 got=$got"
check "Q: unwritable marker directory: state unchanged" cmp -s "$T/scratch/before" "$COMPAS_STATE_DIR/s1.json"
check "Q: unwritable marker directory: no marker" test ! -e "$COMPAS_STATE_DIR/quarantine/t:q.json"

# Quarantine phase with strikes below 3 and no marker: denied (phase quarantine is never allowed). Whether a marker must be
# written here is NOT settled by the spec (see the BLOCKER note in the report); no marker assertion is made.
reset_dirs
cstate s1 "$(jq -nc --argjson q "$(E quarantine 2)" --argjson a "$(E execute 0)" '{"t:q":$q,"t:a":$a}')"
dq_s1; got=$?
n=$((n+1)); [[ $got == 2 ]] || fail "Q: quarantine phase with strikes 2 and no marker: dispatch expected rc=2 got=$got"

# ---- Re-gate 7: exact field values. A trailing newline, CR, tab or space is refused or read exactly, never stripped by a
# command substitution: session_id must be an exact id at every entry point, tool_name a plain name, and a stop whose
# agent_transcript_path carries a suffix reads no transcript (no change). Each deny has an allowed baseline beside it. ----
exact_seed() { cstate s1 "$(jq -nc --argjson a "$(E execute 0)" '{"t:a":$a}')"; }
exact_seed
hook 'exact: base main dispatch allowed' 0 pretool "$(mainagent logic haiku "$(P t:a)")"
exact_seed
hook 'exact: base subagent-stop allowed' 0 subagent-stop "$(stp logic 'no verdict' "$(LT a)")"
for esc in '\n' '\r' '\t' ' '; do
  hook "exact: session-start session_id ends $esc denied" 2 session-start "$(jq -c ".session_id = \"ss1$esc\"" <<<'{"session_id":"x"}')"
  check "exact: session-start session_id ends $esc wrote no state" bash -c "! ls '$COMPAS_STATE_DIR' 2>/dev/null | grep -q '^ss1'"
  exact_seed; hook "exact: main pretool session_id ends $esc denied" 2 pretool "$(jq -c ".session_id += \"$esc\"" <<<"$(mainagent logic haiku "$(P t:a)")")"
  exact_seed; hook "exact: subagent-stop session_id ends $esc denied" 2 subagent-stop "$(jq -c ".session_id += \"$esc\"" <<<"$(stp logic 'no verdict' "$(LT a)")")"
  exact_seed; hook "exact: main pretool tool_name ends $esc denied" 2 pretool "$(jq -c ".tool_name += \"$esc\"" <<<"$(mainagent logic haiku "$(P t:a)")")"
  exact_seed; hook "exact: main pretool subagent_type ends $esc denied" 2 pretool "$(jq -c ".tool_input.subagent_type += \"$esc\"" <<<"$(mainagent logic haiku "$(P t:a)")")"
  exact_seed; hook "exact: main pretool model ends $esc denied" 2 pretool "$(jq -c ".tool_input.model += \"$esc\"" <<<"$(mainagent logic haiku "$(P t:a)")")"
  mexp=2; [[ $esc == '\n' || $esc == '\r' ]] && mexp=0  # a newline ends the marker line; CR is the one allowed suffix
  exact_seed; hook "exact: main pretool marker line ends $esc (exact marker rule)" "$mexp" pretool "$(jq -c ".tool_input.prompt = \"TRACK: t:a$esc\\nbody\"" <<<"$(mainagent logic haiku x)")"
  exact_seed; hook "exact: stop agent_transcript_path ends $esc: no transcript read, exit 0" 0 subagent-stop "$(jq -c ".agent_transcript_path += \"$esc\"" <<<"$(stp logic 'VERDICT: PASS' "$(LT a)")")"
  ok_entry "exact: stop agent_transcript_path ends $esc leaves the entry" s1 't:a' '.phase == "execute" and .strikes == 0'
done
# A trailing CR on the marker line is the one allowed suffix; the body may end in a newline.
exact_seed; hook 'exact: main marker line ends CR allowed' 0 pretool "$(jq -c '.tool_input.prompt = "TRACK: t:a\r\nbody"' <<<"$(mainagent logic haiku x)")"
# cwd with a trailing newline is kept verbatim (no such directory here, so the Git root falls back to it): the dispatch is
# still judged on its other fields.
exact_seed; hook 'exact: main pretool cwd ends newline still judged (allowed)' 0 pretool "$(jq -c '.cwd += "\n"' <<<"$(mainagent logic haiku "$(P t:a)")")"
# A non-Teacher agent_type with a trailing newline must not be treated as the Teacher on a grade entry.
seed_vt
hook 'exact: stop agent_type with a trailing newline is not the Teacher' 0 subagent-stop "$(jq -c '.agent_type += "\n"' <<<"$(stp action 'VERDICT: PASS' "$(LT a)")")"
ok_entry 'exact: Teacher-like agent_type with a newline leaves the grade entry' s1 't:a' '.phase == "grade" and .strikes == 0'

# ---- Re-gate 9 (learning FAIL): every allowed main-thread dispatch closes an open FAIL (spec Requirements 5 and 13). The
# Explore-haiku allow path has its cases above; restart gets one here. Each case seeds an
# open counted FAIL, runs one allowed dispatch, then checks the FAIL is closed and learning exits 1 without reversing a strike.
reset_dirs
cstate s1 "$(jq -nc --argjson d "$(E done 2 '{"last_fail":{"class":"counted","open":true}}')" '{"t:d":$d}')"
hook 'restart: allowed Explore haiku dispatch from done' 0 pretool "$(mainagent Explore haiku "$(P t:d)")"
ok_entry 'restart: explore, strikes 0' s1 't:d' '.phase == "explore" and .strikes == 0'
ok_entry 'restart: open FAIL closed, class kept' s1 't:d' '.last_fail == {"class":"counted","open":false}'
LRN 'restart: learning after the dispatch exits 1 (no open FAIL)' 1 t:d
ok_entry 'restart: learning changed nothing' s1 't:d' '.strikes == 0 and .last_fail == {"class":"counted","open":false}'
# The READ-ONLY logic recon fallback is gone: logic haiku with READ-ONLY is denied from done and from explore.
reset_dirs
cstate s1 "$(jq -nc --argjson d "$(E done 2 '{"last_fail":{"class":"counted","open":true}}')" '{"t:d":$d}')"
hook 'no recon fallback: logic READ-ONLY haiku denied from done' 2 pretool "$(mainagent logic haiku $'TRACK: t:d\nREAD-ONLY recon')"
reset_dirs
cstate s1 "$(jq -nc --argjson e "$(E explore 1 '{"last_fail":{"class":"counted","open":true}}')" '{"t:e":$e}')"
hook 'no recon fallback: logic READ-ONLY haiku denied in explore' 2 pretool "$(mainagent logic haiku $'TRACK: t:e\nREAD-ONLY recon')"

# ---- Re-gate 10 (learning FAIL, fresh Grade 1 attempt; spec Requirements 3, 4 and 6): every denial and stop note names its
# required elements, and the overlapping conditions are tested as combinations: session state (present, absent, corrupt) x
# transcript (absent, rejected, missing, unknown label, known label) x prompt label (none, other, same).
reset_dirs; gate_seed; cp "$COMPAS_STATE_DIR/s1.json" "$T/scratch/r10.json"
R10L='known labels: t:a t:b t:c t:k t:v t:e t:p t:g t:d t:q'
# r10st STATE: session s1 is the gate_seed state (present), absent, or a corrupt file.
r10st() { rm -f -- "$COMPAS_STATE_DIR/s1.json"; case $1 in present) cp "$T/scratch/r10.json" "$COMPAS_STATE_DIR/s1.json" ;; corrupt) printf '{' >"$COMPAS_STATE_DIR/s1.json" ;; esac; }
# r10lab STATE: the known labels text the denial must name for STATE (none when the state is absent or invalid).
r10lab() { case $1 in present) printf '%s' "$R10L" ;; *) printf 'known labels: none' ;; esac; }
# r10p KIND: the transcript path for KIND (none, rel, missing, zz = unknown label, good = known label t:a).
r10p() { case $1 in none) printf -- '-' ;; rel) printf 'tr/L-a.jsonl' ;; missing) printf '%s/L-missing10.jsonl' "$TR" ;; zz) LT zz ;; good) LT a ;; esac; }
# exact_err NAME TEXT: the last hook call wrote exactly the one stderr line TEXT.
exact_err() { n=$((n+1)); [[ $(cat "$T/scratch/err") == "$2" ]] || fail "$1: stderr is [$(cat "$T/scratch/err")], want [$2]"; }
# Child dispatch, every combination. Unresolved (none, rel, missing) names TRACK: (unresolved); zz names TRACK: t:zz;
# good names TRACK: t:a. All name the known labels of the state. (present x good is allowed: haiku at strikes 0.)
for st in present absent corrupt; do
  for k in none rel missing zz good; do
    [[ $st == present && $k == good ]] && continue
    case $k in none|rel|missing) nd='TRACK: (unresolved)' ;; zz) nd='TRACK: t:zz' ;; good) nd='TRACK: t:a' ;; esac
    r10st "$st"
    hook "r10 child $st x $k: denied, TRACK and labels" 2 pretool "$(childagent logic haiku "$(P t:a)" "$(r10p "$k")")" "$nd" "$(r10lab "$st")"
  done
  # Prompt label x transcript label: an unknown transcript label with a different prompt label, and a known transcript
  # label with a different prompt label. Both name their TRACK label and the labels, whatever the state.
  r10st "$st"; hook "r10 child $st x unknown zz x prompt t:a: TRACK: t:zz and labels" 2 pretool "$(childagent logic haiku "$(P t:a)" "$(r10p zz)")" 'TRACK: t:zz' "$(r10lab "$st")"
  r10st "$st"; hook "r10 child $st x known t:a x prompt t:b: TRACK: t:a and labels" 2 pretool "$(childagent logic haiku "$(P t:b)" "$(r10p good)")" 'TRACK: t:a' "$(r10lab "$st")"
done
# Main thread: no marker, a malformed marker and an unknown label each name TRACK and the labels, on every state.
for st in present absent corrupt; do
  r10st "$st"; hook "r10 main $st: no marker denied with TRACK and labels" 2 pretool "$(mainagent logic haiku 'no marker here')" 'TRACK: (unresolved)' "$(r10lab "$st")"
  r10st "$st"; hook "r10 main $st: malformed marker denied with TRACK and labels" 2 pretool "$(mainagent logic haiku $'TRACK: t:a \nbody')" 'TRACK: (unresolved)' "$(r10lab "$st")"
  r10st "$st"; hook "r10 main $st: marker t:zz denied with TRACK: t:zz and labels" 2 pretool "$(mainagent logic haiku "$(P t:zz)")" 'TRACK: t:zz' "$(r10lab "$st")"
  if [[ $st != present ]]; then r10st "$st"; hook "r10 main $st: marker t:a denied with TRACK: t:a and labels" 2 pretool "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$(r10lab "$st")"; fi
done
# Stop notes (Requirement 6, exact text): unresolved, absent state and unknown label each print the one note and exit 0.
r10st present; hook 'r10 stop unresolved: exit 0' 0 subagent-stop "$(stp logic '' -)"
exact_err 'r10 stop unresolved (present)' 'compas: subagent stop with no resolvable TRACK: (unresolved); state unchanged'
r10st present; hook 'r10 stop rejected path: exit 0' 0 subagent-stop "$(stp logic '' "$(r10p rel)")"
exact_err 'r10 stop rejected path (present)' 'compas: subagent stop with no resolvable TRACK: (unresolved); state unchanged'
r10st absent; hook 'r10 stop unresolved (absent): exit 0' 0 subagent-stop "$(stp logic '' "$(r10p missing)")"
exact_err 'r10 stop missing transcript (absent)' 'compas: subagent stop with no resolvable TRACK: (unresolved); state unchanged'
r10st corrupt; hook 'r10 stop unresolved (corrupt): exit 0' 0 subagent-stop "$(stp logic '' "$(r10p none)")"
exact_err 'r10 stop unresolved (corrupt)' 'compas: subagent stop with no resolvable TRACK: (unresolved); state unchanged'
r10st present; hook 'r10 stop unknown zz (present): exit 0' 0 subagent-stop "$(stp logic '' "$(r10p zz)")"
exact_err 'r10 stop unknown label (present)' 'compas: subagent stop with no resolvable TRACK: t:zz; state unchanged'
cmp -s "$T/scratch/r10.json" "$COMPAS_STATE_DIR/s1.json"; n=$((n+1)); [[ $? == 0 ]] || fail 'r10 stop unknown label: state changed'
r10st absent; hook 'r10 stop absent state, known label t:a: exit 0' 0 subagent-stop "$(stp logic '' "$(r10p good)")"
exact_err 'r10 stop absent state (known label t:a)' 'compas: subagent stop with no resolvable TRACK: t:a; state unchanged'

# ---- Re-gate 11 (learning FAIL; spec Requirements 4 and 6). (a) A malformed child marker is judged on the ordered child path,
# after the transcript label, the state presence and validity, and the unknown-label check, never before them. Each pair
# of overlapping conditions is tested: malformed marker x transcript (none, rel, missing, zz, good) x state (present, absent,
# corrupt).
MAL=$'TRACK: t:a \nbody'
for st in present absent corrupt; do
  for k in none rel missing zz good; do
    r10st "$st"
    case $k in
      none|rel|missing) nd='TRACK: (unresolved)'; why='no resolvable transcript label' ;;
      zz) nd='TRACK: t:zz'
        case $st in present) why='unknown transcript label' ;; absent) why='no compas state' ;; corrupt) why='bad compas state' ;; esac ;;
      good) nd='TRACK: t:a'
        case $st in present) why='the child TRACK marker is not an exact valid label line' ;; absent) why='no compas state' ;; corrupt) why='bad compas state' ;; esac ;;
    esac
    hook "r11 malformed marker x $st x $k: denied by the ordered child path" 2 pretool "$(childagent logic haiku "$MAL" "$(r10p "$k")")" "$nd" "$why" "$(r10lab "$st")"
  done
done
# Exact text for the two pairs the learning FAIL named: malformed marker + missing transcript, malformed marker + unknown label.
r10st present; hook 'r11 malformed + missing transcript: denied' 2 pretool "$(childagent logic haiku "$MAL" "$(r10p missing)")" 'TRACK: (unresolved)'
exact_err 'r11 malformed + missing transcript: exact text' "compas: TRACK: (unresolved); child call has no resolvable transcript label (transcript_path absent, unreadable, outside the root, or without a TRACK marker); $R10L"
r10st present; hook 'r11 malformed + unknown zz: denied' 2 pretool "$(childagent logic haiku "$MAL" "$(r10p zz)")" 'TRACK: t:zz'
exact_err 'r11 malformed + unknown zz: exact text' "compas: TRACK: t:zz; unknown transcript label; $R10L"
r10st present; hook 'r11 malformed + known t:a: denied' 2 pretool "$(childagent logic haiku "$MAL" "$(r10p good)")" 'TRACK: t:a'
exact_err 'r11 malformed + known t:a: exact text' "compas: TRACK: t:a; the child TRACK marker is not an exact valid label line; $R10L"

# ---- Re-gate 11 (learning FAIL; spec Requirement 6): a no-op stop writes nothing. The state file keeps its bytes, inode and
# mtime (mtime is set to 2000 first, so a write would show). The Teacher no-verdict stop prints the Teacher note; the other
# no-op kinds keep the generic no-transition note. Each no-op kind is tested.
TNV='compas: grade-phase Teacher stop yielded no VERDICT line; state unchanged'
noop_snap() { touch -d '2000-01-01T00:00:00Z' "$COMPAS_STATE_DIR/s1.json"; cp -- "$COMPAS_STATE_DIR/s1.json" "$T/scratch/noop.copy"; stat -c '%i %Y' "$COMPAS_STATE_DIR/s1.json" >"$T/scratch/noop.stat"; }
noop_same() { n=$((n+1)); cmp -s "$T/scratch/noop.copy" "$COMPAS_STATE_DIR/s1.json" && [[ $(stat -c '%i %Y' "$COMPAS_STATE_DIR/s1.json") == "$(cat "$T/scratch/noop.stat")" ]] || fail "$1: state bytes, inode or mtime changed"; }
reset_dirs; seed_vt; noop_snap
hook 'noop teacher no message verdict (grade): exit 0' 0 subagent-stop "$(stp action 'the review is still running' "$(LT a)")"
exact_err 'noop teacher no verdict: Teacher note' "$TNV"; noop_same 'noop teacher no verdict'
reset_dirs; seed_vt; noop_snap
hook 'noop teacher VERDICT-like but not a verdict (grade): exit 0' 0 subagent-stop "$(stp action $'x\nVERDICT: MAYBE' "$(LT a)")"
exact_err 'noop teacher malformed verdict: Teacher note' "$TNV"; noop_same 'noop teacher malformed verdict'
reset_dirs; seed_vt; noop_snap
hook 'noop teacher empty message, no handback (grade): exit 0' 0 subagent-stop "$(stp action '' "$(LT a)")"
exact_err 'noop teacher empty message: Teacher note' "$TNV"; noop_same 'noop teacher empty message'
reset_dirs; seed_vt; noop_snap
hook 'noop logic stop in grade: exit 0' 0 subagent-stop "$(stp logic 'x' "$(LT a)")"
exact_err 'noop student stop in grade: generic note' 'compas: stop: no transition for t:a in phase grade; state unchanged'; noop_same 'noop student stop in grade'
reset_dirs; seed_vt; noop_snap
hook 'noop Explore stop in execute: exit 0' 0 subagent-stop "$(stp Explore 'x' "$(LT b)")"
exact_err 'noop explore stop in execute: generic note' 'compas: stop: no transition for t:b in phase execute; state unchanged'; noop_same 'noop explore stop in execute'
reset_dirs; seed_vt; noop_snap
hook 'noop Teacher stop in execute (not grade): exit 0' 0 subagent-stop "$(stp action $'x\nVERDICT: PASS' "$(LT b)")"
exact_err 'noop teacher stop in execute: generic note' 'compas: stop: no transition for t:b in phase execute; state unchanged'; noop_same 'noop teacher stop in execute'
# The Teacher note is for grade only: a Teacher stop with no verdict on a non-grade entry is a generic no-op.
reset_dirs; seed_vt; noop_snap
hook 'noop Teacher no verdict in execute: exit 0' 0 subagent-stop "$(stp action 'no verdict' "$(LT b)")"
exact_err 'noop teacher no verdict in execute: generic note' 'compas: stop: no transition for t:b in phase execute; state unchanged'; noop_same 'noop teacher no verdict in execute'

# ---- Infrastructure failures on the Agent/Task dispatch path (Teacher gate 14; spec Requirements 3 and 4). Every failure
# prints exactly ONE stderr line that names TRACK: <label> (the child's transcript label, or the main thread's prompt label,
# (unresolved) when none) and the known labels; no shell error line precedes it. Exit 2 in every case.
infra() { # NAME PAYLOAD TRACK_TEXT LABELS_TEXT
  local name=$1 pl=$2
  hook "$name" 2 pretool "$pl" "$3" "$4"
  n=$((n+1)); [[ $(grep -c . "$T/scratch/err") == 1 ]] || fail "$name: want exactly one stderr line: $(cat "$T/scratch/err")"
}
# (a) State-dir creation failure: the state directory path runs through a regular file, so mkdir cannot create it. No state
# can exist there, so the labels are none.
reset_dirs; gate_seed; : >"$T/blk"; SD=$COMPAS_STATE_DIR; COMPAS_STATE_DIR=$T/blk/compas
infra 'inf state-dir creation: child' "$(childagent logic haiku "$(P t:a)" "$(LT a)")" 'TRACK: t:a' 'known labels: none'
infra 'inf state-dir creation: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' 'known labels: none'
COMPAS_STATE_DIR=$SD; rm -f -- "$T/blk"
# (b) s1.lock exists as a directory, so the session lock cannot be opened. The state is readable: the labels are named.
reset_dirs; gate_seed; mkdir "$COMPAS_STATE_DIR/s1.lock"
infra 'inf lock as directory: child' "$(childagent logic haiku "$(P t:a)" "$(LT a)")" 'TRACK: t:a' "$R10L"
infra 'inf lock as directory: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$R10L"
rmdir "$COMPAS_STATE_DIR/s1.lock"
# (c) Unreadable state file (mode 000): the state cannot be validated, so no labels can be read.
reset_dirs; gate_seed; chmod 000 "$COMPAS_STATE_DIR/s1.json"
infra 'inf unreadable state: child' "$(childagent logic haiku "$(P t:a)" "$(LT a)")" 'TRACK: t:a' 'known labels: none'
infra 'inf unreadable state: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' 'known labels: none'
chmod 600 "$COMPAS_STATE_DIR/s1.json"
# (d) Read-only state directory for a fresh session: the session lock file cannot be created; the state is readable.
reset_dirs; gate_seed; cp "$COMPAS_STATE_DIR/s1.json" "$COMPAS_STATE_DIR/sr.json"; chmod 500 "$COMPAS_STATE_DIR"
infra 'inf read-only state dir: child' "$(childagent logic haiku "$(P t:a)" "$(LT a)" | jq -c '.session_id = "sr"')" 'TRACK: t:a' "$R10L"
infra 'inf read-only state dir: main' "$(mainagent logic haiku "$(P t:a)" | jq -c '.session_id = "sr"')" 'TRACK: t:a' "$R10L"
chmod 700 "$COMPAS_STATE_DIR"
# (e) A tool_name that starts with Agent but is not a plain name (a trailing newline) is still an Agent dispatch: TRACK and labels.
reset_dirs; gate_seed
infra 'inf Agent-like tool_name: child' "$(childagent logic haiku "$(P t:a)" "$(LT a)" | jq -c '.tool_name = "Agent\n"')" 'TRACK: t:a' "$R10L"
infra 'inf Agent-like tool_name: main' "$(mainagent logic haiku "$(P t:a)" | jq -c '.tool_name = "Agent\n"')" 'TRACK: t:a' "$R10L"

# (f) PATH shims reach the three main-thread state-write sites (a child dispatch never writes state, so it never reaches them).
# Each shim is a real fault: flock that cannot lock, mv that cannot replace the state file, jq that cannot produce the new
# state; and a state directory that is read-only after the session lock exists (mktemp cannot create the temp file).
REALJQ=$(command -v jq); mkdir -p "$T/shim"; SHIM_PATH=$PATH
shim() { printf '#!/bin/bash\n%s\n' "$2" >"$T/shim/$1"; chmod +x "$T/shim/$1"; PATH=$T/shim:$SHIM_PATH; }
unshim() { rm -f -- "$T/shim"/*; PATH=$SHIM_PATH; }
reset_dirs; gate_seed; shim flock 'exit 1'
infra 'inf flock failure: child' "$(childagent logic haiku "$(P t:a)" "$(LT a)")" 'TRACK: t:a' "$R10L"
infra 'inf flock failure: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$R10L"
unshim
reset_dirs; gate_seed; shim mv 'exit 1'
infra 'inf state write failure: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$R10L"
unshim; n=$((n+1)); ls "$COMPAS_STATE_DIR"/.compas.* >/dev/null 2>&1 && fail 'inf state write failure: temp file left behind'
reset_dirs; gate_seed; : >"$COMPAS_STATE_DIR/s1.lock"; chmod 500 "$COMPAS_STATE_DIR"
infra 'inf read-only state dir after the session lock: main (label lock site)' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$R10L"
chmod 700 "$COMPAS_STATE_DIR"
reset_dirs; gate_seed; shim jq "[[ \$1 == -er ]] && exit 1; exec $REALJQ \"\$@\""
infra 'inf state transition failure: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$R10L"
unshim; n=$((n+1)); ls "$COMPAS_STATE_DIR"/.compas.* >/dev/null 2>&1 && fail 'inf state transition failure: temp file left behind'

# (g) Gate 15 mutation sweep: every remaining agent_deny, track_deny and payload_deny site on the Agent/Task path is pinned by a
# row that names TRACK: <label> (or (unresolved)) and the known labels, with exactly one stderr line.
reset_dirs; gate_seed; shim mktemp "[[ \"\$*\" == *.compas.* ]] && exit 1; exec $(command -v mktemp) \"\$@\""
infra 'inf mktemp failure in apply: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$R10L"
unshim
reset_dirs; gate_seed; shim jq "[[ \" \$* \" == *' --arg tk '* ]] && exit 1; exec $REALJQ \"\$@\""
infra 'inf dispatch decision failure: main' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a' "$R10L"
unshim
reset_dirs; gate_seed
UNR='TRACK: (unresolved)'
infra 'trk child tool_input not an object' "$(childagent logic haiku "$(P t:a)" "$(LT a)" | jq -c '.tool_input="x"')" "$UNR" "$R10L"
infra 'trk child Explore' "$(childagent Explore haiku "$(P t:a)" "$(LT a)")" "$UNR" "$R10L"
infra 'trk child other subagent type' "$(childagent Bash haiku "$(P t:a)" "$(LT a)")" "$UNR" "$R10L"
infra 'trk child bad model' "$(childagent logic gpt-9 "$(P t:a)" "$(LT a)")" "$UNR" "$R10L"
infra 'trk child labelled call on a verify entry' "$(childagent logic haiku "$(P t:v)" "$(LT v)")" 'TRACK: t:v; child call is refused' "$R10L"
infra 'trk child above its grade' "$(childagent logic sonnet "$(P t:a)" "$(LT a)")" 'TRACK: t:a; subagent model is above' "$R10L"
infra 'trk main tool_input not an object' "$(mainagent logic haiku "$(P t:a)" | jq -c '.tool_input="x"')" "$UNR" "$R10L"
infra 'trk main dispatch the entry rejects' "$(mainagent logic haiku "$(P t:v)")" 'TRACK: t:v; dispatch refused' "$R10L"
infra 'trk main quarantine at dispatch' "$(mainagent logic opus "$(P t:k)")" 'TRACK: t:k; reached' "$R10L"
reset_dirs; gate_seed; mk t:a
infra 'trk main label with a quarantine marker' "$(mainagent logic haiku "$(P t:a)")" 'TRACK: t:a; the label is quarantined' "$R10L"
reset_dirs; gate_seed; shim mktemp "[[ \"\$*\" == *quarantine/.tmp.* ]] && exit 1; exec $(command -v mktemp) \"\$@\""
infra 'trk main quarantine marker not written' "$(mainagent logic opus "$(P t:k)")" 'TRACK: t:k; quarantine marker not written' "$R10L"
unshim
reset_dirs; gate_seed
infra 'trk invalid session id: child' "$(childagent logic haiku "$(P t:a)" "$(LT a)" | jq -c '.session_id="a b"')" "$UNR" 'known labels: none'
infra 'trk invalid session id: main' "$(mainagent logic haiku "$(P t:a)" | jq -c '.session_id="a b"')" "$UNR" 'known labels: none'
# payload_deny on an Agent call: payload-level refusals (NUL, session id) name TRACK: (unresolved) and the labels of the id the text carries.
infra 'trk escaped NUL in the prompt' "$(mainagent logic haiku "$(P t:a)" | jq -c '.tool_input.prompt += "\u0000"')" "$UNR" "$R10L"
infra 'trk session id not a string' "$(mainagent logic haiku "$(P t:a)" | jq -c '.session_id=5')" "$UNR" 'known labels: none'
infra 'trk empty session id' "$(mainagent logic haiku "$(P t:a)" | jq -c '.session_id=""')" "$UNR" 'known labels: none'
pl=$(mainagent logic haiku "$(P t:a)")
{ printf '%s' "$pl"; printf '\0'; } | bash "$G" pretool >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 2 && $(grep -c . "$T/scratch/err") == 1 && $(cat "$T/scratch/err") == *"$UNR"*"$R10L"* ]] || fail "trk raw NUL: rc=$got: $(cat "$T/scratch/err")"
# The session id read after validation: a jq that cannot read it (real fault) is a payload refusal that still names TRACK:.
shim jq "[[ \$2 == '(.session_id) + \"x\"' ]] && exit 1; exec $REALJQ \"\$@\""
infra 'trk session id unreadable' "$(mainagent logic haiku "$(P t:a)")" "$UNR" "$R10L"
unshim

# ---- Findings (i41 slice 1): a FAIL stop stores bounded blocking lines; a quarantine dispatch names them, the reset line and the restart clause ----
aa=$(printf 'a%.0s' $(seq 2047)); bb=$(printf 'a%.0s' $(seq 3000))
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" '{"t:g":$g}')"
hook 'findings: FAIL stores blocking lines joined' 0 subagent-stop "$(stp action $'Blocker one\r\n\n   \nBlocker two\nVERDICT: FAIL' "$(LT g)")"
ok_entry 'findings: blank, CR and VERDICT lines dropped' s1 't:g' '.last_fail.findings == "Blocker one Blocker two" and .last_fail.class == "counted"'
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" '{"t:g":$g}')"
hook 'findings: long message capped at 2048 bytes' 0 subagent-stop "$(stp action "$bb"$'\nVERDICT: FAIL' "$(LT g)")"
ok_entry 'findings: capped at 2048 bytes' s1 't:g' '.last_fail.findings | utf8bytelength == 2048'
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" '{"t:g":$g}')"
hook 'findings: multibyte char straddling the cut dropped' 0 subagent-stop "$(stp action "$aa"$'é\nVERDICT: FAIL' "$(LT g)")"
ok_entry 'findings: straddling char dropped, valid UTF-8 prefix kept' s1 't:g' ".last_fail.findings == \"$aa\""
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" '{"t:g":$g}')"
{ rec 'TRACK: t:g'; hb $'x\nVERDICT: FAIL'; } >"$TR/F-nul.jsonl"
hook 'findings: NUL in the message gives empty findings' 0 subagent-stop "$(printf '{"session_id":"s1","cwd":"%s","agent_type":"action","agent_transcript_path":"%s","last_assistant_message":"bad\\u0000 Blocker\\nVERDICT: FAIL"}' "$T/scratch" "$TR/F-nul.jsonl")"
ok_entry 'findings: NUL gives empty findings' s1 't:g' '.last_fail.findings == ""'
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" '{"t:g":$g}')"
hook 'findings: PASS still clears last_fail' 0 subagent-stop "$(stp action $'Blocker one\nVERDICT: PASS' "$(LT g)")"
ok_entry 'findings: PASS sets last_fail null' s1 't:g' '.last_fail == null and .phase == "done"'
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson k "$(E execute 3 '{"last_fail":{"class":"counted","open":true,"findings":"Blocker one"}}')" '{"t:k":$k}')"
hook 'findings: quarantine names findings, reset line and restart clause on one line' 2 pretool "$(mainagent logic opus "$(P t:k)")" 'findings: Blocker one' "run from a shell outside Claude: $(realpath -- "$G") reset --session s1 --track t:k; after reset the entry restarts at explore, strikes 0, and the next dispatch is Explore haiku" 'reached 3 strikes: quarantined at this dispatch (human reset required)'
ok_entry 'findings: quarantined entry' s1 't:k' '.phase == "quarantine"'
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson k "$(E execute 3 '{"last_fail":{"class":"counted","open":true}}')" '{"t:k":$k}')"
hook 'findings: absent pointer gives the transcript note' 2 pretool "$(mainagent logic opus "$(P t:k)")" 'findings: no findings stored; read the last Teacher grade in the session transcript' 'run from a shell outside Claude:'
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson k "$(E execute 3 '{"last_fail":{"class":"counted","open":true,"findings":5}}')" '{"t:k":$k}')"
hook 'findings: non-string pointer gives the transcript note' 2 pretool "$(mainagent logic opus "$(P t:k)")" 'findings: no findings stored; read the last Teacher grade in the session transcript'
# Quoted reset line (i41 crosscheck): a copy under a directory with a space prints the reset command shell-quoted, and it still names TRACK.
SPD="$T/sp ace"; mkdir -p "$SPD"; cp "$G" "$SPD/compas.sh"; cp "$(dirname "$G")/compas-validate.jq" "$SPD/"
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson k "$(E execute 3 '{"last_fail":{"class":"counted","open":true,"findings":"Blocker one"}}')" '{"t:k":$k}')"
printf '%s' "$(mainagent logic opus "$(P t:k)")" | bash "$SPD/compas.sh" pretool >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 2 && $(grep -c . "$T/scratch/err") == 1 ]] || fail "quoted reset: rc=$got: $(cat "$T/scratch/err")"
n=$((n+1)); grep -qF -- "run from a shell outside Claude: $(printf '%q' "$SPD/compas.sh") reset --session s1 --track t:k; after reset" "$T/scratch/err" || fail "quoted reset line lacks the shell-quoted path: $(cat "$T/scratch/err")"
n=$((n+1)); grep -qF -- '/sp\ ace/compas.sh' "$T/scratch/err" || fail "quoted reset line lacks the escaped space: $(cat "$T/scratch/err")"
# Quarantine reset line (i41 codex): the command the message hands the agent is refused, in every form it can print.
# A: the printed command (from the copy under a space) is the one the guard refuses for a child and for the main thread.
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson k "$(E execute 3 '{"last_fail":{"class":"counted","open":true,"findings":"Blocker one"}}')" '{"t:k":$k}')"
printf '%s' "$(mainagent logic opus "$(P t:k)")" | bash "$SPD/compas.sh" pretool >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 2 ]] || fail "quarantine (space path) rc=$got: $(cat "$T/scratch/err")"
qcmd=$(cat "$T/scratch/err"); qcmd=${qcmd#*run from a shell outside Claude: }; qcmd=${qcmd%%; after reset*}
n=$((n+1)); [[ $qcmd == *'/sp\ ace/compas.sh reset --session s1 --track t:k' ]] || fail "printed reset line not extracted: [$qcmd]"
hook 'quarantine reset line: child refused' 2 pretool "$(cbp "$qcmd")" 'subagents may not run compas reset'
hook 'quarantine reset line: main thread refused' 2 pretool "$(bp "$qcmd")" 'compas reset is human-only'
# B: a quoted path to the script still matches the phase and learning guards for a child.
P=$(printf '%q' "$SPD/compas.sh")
hook 'child: quoted-path phase denied' 2 pretool "$(cbp "$P phase t:a explore")" 'subagents may not change the plan phase'
hook 'child: quoted-path learning denied' 2 pretool "$(cbp "$P learning t:a")" 'subagents may not record learning'
# C: plain use of a quoted directory is not over-blocked.
hook 'child: ls of a quoted directory allowed' 0 pretool "$(cbp "ls $(printf '%q' "$SPD")/")"
# D: a reset through a plain path is refused for a child.
hook 'child: /x path reset denied' 2 pretool "$(cbp '/x/compas.sh reset --session s1')" 'compas:'
# E: a script under a directory whose name has a tab: %q prints $'...', so the message prints the placeholder instead.
D2="$T/a$(printf '\t')b"; mkdir -p "$D2"; cp "$G" "$D2/compas.sh"; cp "$(dirname "$G")/compas-validate.jq" "$D2/"
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson k "$(E execute 3 '{"last_fail":{"class":"counted","open":true,"findings":"Blocker one"}}')" '{"t:k":$k}')"
printf '%s' "$(mainagent logic opus "$(P t:k)")" | bash "$D2/compas.sh" pretool >"$T/scratch/out" 2>"$T/scratch/err"; got=$?
n=$((n+1)); [[ $got == 2 && $(grep -c . "$T/scratch/err") == 1 ]] || fail "tab path quarantine rc=$got: $(cat "$T/scratch/err")"
n=$((n+1)); grep -qF -- '/PATH/TO/compas.sh reset --session s1 --track t:k' "$T/scratch/err" || fail "tab path: placeholder missing: $(cat "$T/scratch/err")"
n=$((n+1)); ! grep -qF -- "\$'" "$T/scratch/err" || fail "tab path: \$' form printed: $(cat "$T/scratch/err")"
hook 'tab path: placeholder reset line denied for a child' 2 pretool "$(cbp '/PATH/TO/compas.sh reset --session s1 --track t:k')" 'subagents may not run compas reset'
# F: C1 controls and U+2028/U+2029 are stripped from stored findings; U+00A0 is not a control and stays.
m=$(printf 'Blocker\xc2\x85 one\xc2\x9f two\xe2\x80\xa8 three\xe2\x80\xa9 four\xc2\xa0five\tsix\nVERDICT: FAIL')
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" '{"t:g":$g}')"
hook 'findings: C1 and U+2028/9 stripped' 0 subagent-stop "$(stp action "$m" "$(LT g)")"
ok_entry 'findings: C1 and U+2028/9 stripped' s1 't:g' '.last_fail.findings == "Blocker one two three four five six" and (.last_fail.findings | test("[\u0080-\u009f  ]") | not)'
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
# Control characters (i41 crosscheck): ESC, other C0 bytes and DEL are not stored; tab becomes a space.
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"
cstate s1 "$(jq -nc --argjson g "$(E grade 0)" '{"t:g":$g}')"
hook 'findings: control characters stripped' 0 subagent-stop "$(stp action $'\e[31mBlocker\x01\x7f one\tTwo\x1b[0m\nVERDICT: FAIL' "$(LT g)")"
ok_entry 'findings: no control characters stored' s1 't:g' '.last_fail.findings == "[31mBlocker one Two[0m"'
reset_dirs; mkdir -p "$COMPAS_STATE_DIR"

echo "cases=$n fail=$f"
[[ $f -eq 0 ]]
