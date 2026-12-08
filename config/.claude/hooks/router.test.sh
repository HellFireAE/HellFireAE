#!/usr/bin/env bash
# Table test for router.sh. Usage: router.test.sh [path-to-router]
G=${1:-$(dirname "$0")/router.sh}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export ROUTER_STATE_DIR=$T/state
n=0; f=0
chk() { # expected exit, subcommand, payload
  local exp=$1 sub=$2 payload=$3 rc
  payload=$(jq -c '.session_id //= "s1"' <<<"$payload")
  bash "$G" "$sub" <<<"$payload" >/dev/null 2>&1; rc=$?
  n=$((n+1)); [[ $rc == "$exp" ]] || { f=$((f+1)); echo "FAIL $sub expected=$exp got=$rc payload=$payload"; }
}
assert() { n=$((n+1)); jq -e "$1" "$ROUTER_STATE_DIR/s1.json" >/dev/null || { f=$((f+1)); echo "FAIL state: $1"; }; }
setstate() { jq "$1" "$ROUTER_STATE_DIR/s1.json" > "$T/new" && mv "$T/new" "$ROUTER_STATE_DIR/s1.json"; }
agent() { jq -nc --arg t "$1" --arg m "$2" --arg p "${3-}" '{tool_name:"Agent",tool_input:({subagent_type:$t,model:$m} + (if $p=="" then {} else {prompt:$p} end))}'; }
stop() { jq -nc --arg t "$1" --arg m "$2" '{session_id:"s1",agent_type:$t,last_assistant_message:$m}'; }
bashpayload() { jq -nc --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}'; }
childbash() { jq -nc --arg c "$1" '{agent_id:"child",tool_name:"Bash",tool_input:{command:$c}}'; }
chk 0 pretool '{}'
chk 0 session-start '{"session_id":"s1"}'
assert '.phase == "explore" and .explored == false and .planned == false and .executed == false and .strikes == 0 and .repo_tier == "unknown" and .session_id == "s1"'
# Explore, then Plan, then Student execute, then Explore verify, then Teacher grade.
chk 0 subagent-stop "$(stop Plan '')"; assert '.phase == "explore"'
chk 0 subagent-stop "$(stop codex:codex-rescue '')"; assert '.phase == "explore"'
chk 0 subagent-stop "$(stop Explore '')"; assert '.phase == "plan" and .explored'
chk 0 subagent-stop "$(stop Explore '')"; assert '.phase == "plan"'
chk 0 subagent-stop "$(stop codex:codex-rescue '')"; assert '.phase == "plan" and (.planned|not)'
chk 0 subagent-stop "$(stop Plan '')"; assert '.phase == "execute" and .planned'
chk 0 subagent-stop "$(stop codex:codex-rescue '')"; assert '.phase == "execute" and (.executed|not)'
chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "verify" and .executed'
chk 0 subagent-stop "$(stop Explore '')"; assert '.phase == "grade"'
chk 0 subagent-stop "$(stop Plan '')"; assert '.phase == "grade"'
chk 0 subagent-stop "$(stop codex:codex-rescue '')"; assert '.phase == "grade"'
chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; assert '.phase == "execute" and (.executed|not) and .strikes == 1'
setstate '.phase="grade" | .executed=true | .strikes=1'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; assert '.phase == "execute" and .strikes == 2 and (.executed|not)'
setstate '.phase="grade" | .strikes=2'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: PASS')"; assert '.phase == "done" and .strikes == 0'
# Quarantine: 3 consecutive FAILs on one phase halt the cycle; PASS clears strikes before that.
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; assert '.phase == "execute" and .strikes == 1'
setstate '.phase="grade" | .strikes=1 | .executed=true'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; assert '.phase == "execute" and .strikes == 2'
setstate '.phase="grade" | .strikes=2 | .executed=true'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; assert '.phase == "quarantine" and .strikes == 3 and (.executed|not)'
chk 2 pretool "$(agent Explore haiku)"; chk 2 pretool "$(agent Plan opus)"; chk 2 pretool "$(agent codex:codex-rescue haiku 'READ-ONLY review --wait')"
chk 2 pretool "$(agent general-purpose opus)"; chk 2 pretool "$(agent claude haiku)"
chk 0 pretool "$(bashpayload 'git status')"; chk 2 pretool '{"tool_name":"Write"}'
chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; assert '.phase == "quarantine" and .strikes == 3'
chk 0 reset '{}'; assert '.phase == "explore" and .strikes == 0 and (.executed|not)'
setstate '.phase="quarantine" | .strikes=3'; chk 0 reset '{}'; assert '.phase == "explore" and .strikes == 0'
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; setstate '.phase="grade"'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: PASS')"; assert '.phase == "done" and .strikes == 0'
setstate '.phase="plan" | .planned=false | .explored=true'; chk 0 subagent-stop "$(stop codex:codex-rescue '')"; assert '.phase == "plan" and (.planned|not)'
setstate '.phase="plan" | .planned=false | .explored=true'; chk 0 pretool "$(agent Plan opus)"; assert '.phase == "plan"'
chk 2 pretool "$(agent codex:codex-rescue haiku 'READ-ONLY review --wait')"
setstate '.phase="explore"'
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop codex:codex-rescue $'VERDICT: PASS\nVERDICT: FAIL')"; assert '.phase == "execute" and .strikes == 1'
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop codex:codex-rescue 'Emit VERDICT: PASS or VERDICT: FAIL')"; assert '.phase == "grade" and .strikes == 0'
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop Plan 'VERDICT: PASS')"; assert '.phase == "grade"'
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop codex:codex-rescue $'notes\n**VERDICT: PASS**')"; assert '.phase == "grade" and .strikes == 0'
V() { setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop codex:codex-rescue "$1")"; }
V $'VERDICT: PASS\nmore text'; assert '.phase == "grade" and .strikes == 0'
V $'VERDICT: FAIL\n'; assert '.phase == "execute" and .strikes == 1'
V $'x\nVERDICT: FAIL\nVERDICT: PASS'; assert '.phase == "done"'
V $'VERDICT: PASS\r\n'; assert '.phase == "done"'
V $'VERDICT: PASS\n  \n\n'; assert '.phase == "done"'
V $'x\nVERDICT: PASS\n\n  \n'; assert '.phase == "done"'
V 'VERDICT: PASS'; assert '.phase == "done"'
for v in '  VERDICT: PASS' 'VERDICT: PASS  ' 'VERDICT: FAIL ' $'\tVERDICT: PASS' $'VERDICT: PASS\t' $'VERDICT: PASS\r\r'; do
  V "$v"; assert '.phase == "grade" and .strikes == 0'
done
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop '{"session_id":"s1","agent_type":"codex:codex-rescue","last_assistant_message":5}'; assert '.phase == "grade" and .strikes == 0'
setstate '.phase="done"'; chk 0 pretool "$(agent Explore haiku)"; assert '.phase == "explore" and (.explored|not) and (.planned|not) and .strikes == 0'
for phase in explore plan execute verify grade done quarantine; do
  for type in Explore Plan codex:codex-rescue general-purpose claude wrong; do
    for model in haiku sonnet opus; do
      for strikes in 0 1 2 3; do
        setstate ".phase=\"$phase\" | .strikes=$strikes"
        exp=2; tp=
        case "$phase:$type" in
          explore:Explore|verify:Explore|done:Explore) [[ $model == haiku ]] && exp=0 ;;
          plan:Plan) [[ $model == opus ]] && exp=0 ;;
          grade:codex:codex-rescue) exp=0; tp='READ-ONLY review --wait' ;;
          execute:general-purpose|execute:claude)
            case "$strikes:$model" in 0:haiku|1:sonnet|2:opus|3:opus) exp=0 ;; esac ;;
        esac
        chk "$exp" pretool "$(agent "$type" "$model" "$tp")"
      done
    done
  done
done
setstate '.phase="grade"'
chk 0 pretool "$(agent codex:codex-rescue haiku 'READ-ONLY review --wait')"
chk 2 pretool "$(agent codex:codex-rescue haiku 'review --wait')"
chk 2 pretool "$(agent codex:codex-rescue haiku 'read-only review')"
chk 2 pretool "$(agent codex:codex-rescue haiku 'READ-ONLY review --write')"
chk 2 pretool "$(agent codex:codex-rescue haiku 'READ-ONLY review --background')"
chk 2 pretool "$(agent codex:codex-rescue haiku)"
chk 2 pretool '{"tool_name":"Agent","tool_input":{"subagent_type":"codex:codex-rescue","model":"haiku","prompt":5}}'
chk 0 pretool "$(agent codex:codex-rescue haiku $'review the diff\nREAD-ONLY --wait')"
chk 2 pretool "$(agent codex:codex-rescue haiku $'READ-ONLY review\n--write')"
for tool in Write Edit MultiEdit NotebookEdit; do chk 2 pretool "{\"tool_name\":\"$tool\"}"; done
# Main thread Bash is ungated, whatever the phase or flags.
for flags in '.explored=false | .planned=false' '.explored=true | .planned=true'; do
  setstate "$flags"
  for cmd in 'git push origin main' 'git reset --hard' 'git add x' 'git commit -m x' 'rm -f .git/index.lock' 'git status;git commit' 'bash -c git' ''; do
    chk 0 pretool "$(bashpayload "$cmd")"
  done
  chk 0 pretool '{"tool_name":"Bash","tool_input":{"command":1}}'
done
# Main-thread test runs are denied (Maintainer owns no test runs); git, conductor and reads stay allowed.
for cmd in 'bash config/.claude/hooks/router.test.sh' 'bash agent-gate.test.sh' 'npm test' 'pnpm run test:unit' 'yarn test' 'pytest -q' 'python3 -m pytest' 'phpunit --filter x' 'ddev exec phpunit' 'make test' 'go test ./...' 'cargo test' 'git status && npm test' 'FOO=1 pytest' 'npx jest' 'true; pytest' 'cd x | vitest'; do
  chk 2 pretool "$(bashpayload "$cmd")"
done
for cmd in 'git status' 'git log --grep=pytest' 'git commit -m "run pytest"' 'echo pytest' 'npm run lint' 'make build' 'grep -rn phpunit docs' 'bash config/.claude/hooks/router.sh pretool' 'ls config/.claude/hooks' 'conductor status' 'bash router.sh resetx'; do
  chk 0 pretool "$(bashpayload "$cmd")"
done
# Router reset is human-only: denied from the main thread, still available to the human shell.
for cmd in 'bash config/.claude/hooks/router.sh reset' 'router.sh reset' 'ROUTER_STATE_DIR=/x bash router.sh reset' '/example/repo/config/.claude/hooks/router.sh reset' 'cd x && bash router.sh reset'; do
  chk 2 pretool "$(bashpayload "$cmd")"
done
# Child (subagent) Bash may run tests; Explore and Plan may not be called from a child.
for cmd in 'bash config/.claude/hooks/router.test.sh' 'npm test' 'pytest'; do chk 0 pretool "$(childbash "$cmd")"; done
childagent() { jq -nc --arg t "$1" '{agent_id:"child",tool_name:"Agent",tool_input:{subagent_type:$t,model:"haiku"}}'; }
for t in Explore Plan; do chk 2 pretool "$(childagent "$t")"; done
chk 0 pretool "$(childagent general-purpose)"
chk 2 pretool '{"agent_id":"child","tool_name":"Task","tool_input":{"subagent_type":"Plan"}}'
# Subagent (child) Bash: git push and send-pack denied; everything else allowed.
for cmd in 'git push' 'git push origin HEAD' '/usr/bin/git push' 'git -C repo push' 'git -c a=b push' 'git --no-pager push' 'cd x && git push' 'echo $(git push)' 'x;git push' 'git send-pack' $'ls\ngit push'; do
  chk 2 pretool "$(childbash "$cmd")"
done
rc=0; bash "$G" pretool <<<'{"agent_id":"child","tool_name":"Bash","tool_input":{"command":"git push"}}' >/dev/null 2>&1 || rc=$?
n=$((n+1)); [[ $rc == 2 ]] || { f=$((f+1)); echo "FAIL child push without session_id rc=$rc"; }
for cmd in 'git status' 'git commit -m x' 'git commit -m push' 'git log --grep=push' 'echo pushgit' 'git pushx' 'gh pr view 1' 'gh pr list' 'gh pr diff 1' 'git fetch origin' 'git log --oneline' 'git remote -v' 'git branch -d local' 'git branch -r' 'git update-ref refs/heads/x HEAD' 'gh api repos/o/r/pulls' 'gh api -X GET repos/o/r' 'gh release view v1' 'bash router.sh pretool'; do
  chk 0 pretool "$(childbash "$cmd")"
done
# Child remote mutation denied (best-effort).
for cmd in 'git remote add x url' 'git remote set-url origin u' 'git remote remove origin' 'git remote rename a b' 'git -C r remote add x y' 'git push --force' 'git push -f origin main' 'gh pr merge 1' 'gh pr close 1' 'gh pr create' 'gh pr review 1 --approve' 'gh -R o/r pr merge 1' 'gh release create v1' 'gh api -X POST repos/o/r/issues' 'gh api repos/o/r --method DELETE' 'gh api repos/o/r --method=PATCH' 'gh api -XPUT x' 'gh api -X delete x' 'git branch -D -r origin/x' 'git branch -r -D origin/x' 'git branch --delete --remotes origin/x' 'git branch -dr origin/x' 'git update-ref -d refs/remotes/origin/x' 'git update-ref refs/remotes/origin/x -d' 'git update-ref --delete refs/remotes/origin/x' 'ls && gh pr merge 2' 'bash router.sh reset' 'bash config/.claude/hooks/router.sh phase p2'; do
  chk 2 pretool "$(childbash "$cmd")"
done
chk 0 pretool '{"agent_id":"child","tool_name":"Write"}'
# Compas guards (spec Requirement 12, Phase 2): compas.sh reset is human-only; compas.sh phase is main-thread only.
for cmd in 'compas.sh reset' 'bash config/.claude/hooks/compas.sh reset' '/example/repo/config/.claude/hooks/compas.sh reset --track t:p1' 'CLAUDE_SESSION_ID=s1 compas.sh reset' 'COMPAS_STATE_DIR=/x bash compas.sh reset --session s1' 'cd x && bash compas.sh reset'; do
  chk 2 pretool "$(bashpayload "$cmd")"
done
for cmd in 'compas.sh reset' 'bash compas.sh reset --track t:p1' 'compas.sh phase t:p2' 'bash config/.claude/hooks/compas.sh phase --session s1 t:p2' 'ls && compas.sh phase t:p2'; do
  chk 2 pretool "$(childbash "$cmd")"
done
for cmd in 'bash config/.claude/hooks/compas.sh phase --session s1 t:p2' 'compas.sh phase t:p1'; do chk 0 pretool "$(bashpayload "$cmd")"; done
for cmd in 'bash compas.sh resetx' 'echo compas.sh' 'grep -n reset compas.sh'; do chk 0 pretool "$(bashpayload "$cmd")"; done
# Plan-phase quarantine: router.sh phase <label> (Maintainer-callable via main-thread Bash, denied from child).
for cmd in 'bash config/.claude/hooks/router.sh phase phase-2' 'router.sh phase p1'; do chk 0 pretool "$(bashpayload "$cmd")"; done
chk 2 phase '{}'; chk 2 phase '{"session_id":"s1"}'
rc=0; bash "$G" phase "bad label" <<<'{"session_id":"s1"}' >/dev/null 2>&1 || rc=$?; n=$((n+1)); [[ $rc == 2 ]] || { f=$((f+1)); echo "FAIL bad label rc=$rc"; }
FAILG() { setstate '.phase="grade"'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; }
PH() { local rc=0; bash "$G" phase "$1" <<<'{"session_id":"s1"}' >/dev/null 2>&1 || rc=$?; n=$((n+1)); [[ $rc == "${2:-0}" ]] || { f=$((f+1)); echo "FAIL phase $1 rc=$rc"; }; }
chk 0 reset '{}'; assert '.plan_phase == ""'
PH phase-1; assert '.plan_phase == "phase-1" and .strikes == 0 and .phase == "execute" and (.executed|not)'
FAILG; assert '.strikes == 1 and .phase == "execute"'
PH phase-1; assert '.plan_phase == "phase-1" and .strikes == 1'
FAILG; assert '.strikes == 2'
PH phase-2; assert '.plan_phase == "phase-2" and .strikes == 0 and .phase == "execute"'
FAILG; assert '.strikes == 1'; FAILG; assert '.strikes == 2'; FAILG; assert '.phase == "quarantine" and .strikes == 3 and .plan_phase == "phase-2"'
PH phase-3 2; assert '.phase == "quarantine" and .plan_phase == "phase-2" and .strikes == 3'
setstate '.phase="grade" | .strikes=2'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: PASS')"; assert '.phase == "done" and .strikes == 0 and .plan_phase == "phase-2"'
# Failures across a phase boundary do not accumulate.
chk 0 reset '{}'; PH a; FAILG; FAILG; PH b; FAILG; FAILG; assert '.phase == "execute" and .strikes == 2 and .plan_phase == "b"'
# Backward compatibility: state without plan_phase is valid.
setstate 'del(.plan_phase) | .phase="grade" | .strikes=0'; chk 0 subagent-stop "$(stop codex:codex-rescue 'VERDICT: FAIL')"; assert '.strikes == 1'
chk 0 pretool "$(agent general-purpose sonnet)"
PH c; assert '.plan_phase == "c" and .strikes == 0'
setstate '.plan_phase=5'; chk 2 pretool "$(agent general-purpose haiku)"
setstate '.plan_phase="c" | .phase="explore"'
# Child gh api: body flags imply POST unless -X/--method GET is explicit.
for cmd in 'gh api repos/o/r/issues -f title=x' 'gh api repos/o/r/issues -F n=1' 'gh api repos/o/r --field a=b' 'gh api repos/o/r --raw-field a=b' 'gh api repos/o/r --input body.json' 'gh api repos/o/r --input=body.json' 'gh api repos/o/r -ftitle=x' 'gh api graphql -f query=x' 'ls; gh api x -f a=b' 'gh api -X GET x; gh api y -f a=b' 'gh api x -F a=1 && echo -x get'; do
  chk 2 pretool "$(childbash "$cmd")"
done
for cmd in 'gh api repos/o/r' 'gh api -X GET repos/o/r -f per_page=5' 'gh api --method GET search/issues -F q=x' 'gh api --method=get x --raw-field a=b' 'gh api -XGET x -f a=b' 'gh api repos/o/r --jq .name' 'gh api repos/o/r --paginate' 'gh pr view 1 -f' 'git log -f gh-api'; do
  chk 0 pretool "$(childbash "$cmd")"
done
# Quote-aware segmenting: separators inside quotes do not split a gh api command; unquoted ; & | still do.
for cmd in "gh api 'repos/o/r/issues?state=open&per_page=10' -f title=x" "gh api \"x?a=1&b=2\" -f a=b" "gh api 'x;y' -F q=1" "echo 'a;b' && gh api y -f a=b" 'gh api -X GET x; gh api y -f a=b' 'gh api -X GET x&gh api y -f a=b'; do
  chk 2 pretool "$(childbash "$cmd")"
done
for cmd in "gh api -X GET 'repos/o/r/issues?state=open&per_page=10' -f title=x" "gh api --method GET 'x?a=1&b=2' -F q=1" "gh api 'x?a=1&b=2'" "gh api 'x?a=1&b=2' && echo done"; do
  chk 0 pretool "$(childbash "$cmd")"
done
# CLI usage: router.sh phase [--session <sid>] <label> and router.sh reset [--session <sid>], no stdin payload.
CLI() { # expected exit, args... (stdin empty, CLAUDE_SESSION_ID unset unless CSID is set)
  local exp=$1 rc=0; shift
  if [[ -n ${CSID-} ]]; then CLAUDE_SESSION_ID=$CSID bash "$G" "$@" </dev/null >/dev/null 2>&1 || rc=$?
  else env -u CLAUDE_SESSION_ID bash "$G" "$@" </dev/null >/dev/null 2>&1 || rc=$?; fi
  n=$((n+1)); [[ $rc == "$exp" ]] || { f=$((f+1)); echo "FAIL cli $* expected=$exp got=$rc"; }
}
CLI 0 reset --session s1; assert '.phase == "explore" and .plan_phase == "" and .strikes == 0'
CLI 0 phase --session s1 cli-1; assert '.plan_phase == "cli-1" and .phase == "execute" and .strikes == 0'
CLI 0 phase cli-2 --session=s1; assert '.plan_phase == "cli-2"'
FAILG; CLI 0 phase --session s1 cli-2; assert '.plan_phase == "cli-2" and .strikes == 1'
CSID=s1 CLI 0 phase cli-3; assert '.plan_phase == "cli-3" and .strikes == 0'
CSID=s1 CLI 0 reset; assert '.phase == "explore" and .plan_phase == ""'
CLI 2 phase cli-4; assert '.plan_phase == ""'
CLI 2 reset
CLI 2 phase --session s1; CLI 2 phase --session s1 'bad label'; CLI 2 phase --session '../x' p; CLI 2 phase --session
CLI 2 reset --session s1 extra; CLI 2 phase --session s1 a b
n=$((n+1)); msg=$(env -u CLAUDE_SESSION_ID bash "$G" reset </dev/null 2>&1); [[ $msg == *--session* && $msg == *CLAUDE_SESSION_ID* ]] || { f=$((f+1)); echo "FAIL cli message: $msg"; }
# --session wins over a stdin payload.
rc=0; bash "$G" phase --session s1 cli-6 <<<'{"session_id":"other"}' >/dev/null 2>&1 || rc=$?; n=$((n+1)); [[ $rc == 0 ]] || { f=$((f+1)); echo "FAIL --session over stdin rc=$rc"; }
assert '.plan_phase == "cli-6"'
# Hook gate still applies to the documented forms: main thread may run phase, never reset; children neither.
chk 0 pretool "$(bashpayload 'bash config/.claude/hooks/router.sh phase --session s1 phase-2')"
for cmd in 'bash config/.claude/hooks/router.sh reset --session s1' 'CLAUDE_SESSION_ID=s1 router.sh reset'; do chk 2 pretool "$(bashpayload "$cmd")"; done
for cmd in 'router.sh phase --session s1 p2' 'router.sh reset --session s1'; do chk 2 pretool "$(childbash "$cmd")"; done
setstate '.plan_phase="c" | .phase="explore"'

setstate '.phase="explore" | .explored=false'
chk 0 subagent-stop '{"agent_id":"child","agent_type":"Explore"}'; assert '.phase == "plan" and .explored'
chk 0 reset '{}'; assert '.phase == "explore" and .strikes == 0'
for i in {1..20}; do bash "$G" subagent-stop <<<"$(stop Explore '')" >/dev/null 2>&1 & done; wait
assert '.phase == "plan" and .explored'
# Gap B (main thread only): READ-ONLY general-purpose haiku recon fallback for explore, verify and done.
fb() { jq -nc --arg p "${1-}" '{tool_name:"Agent",tool_input:{subagent_type:"general-purpose",model:"haiku",prompt:$p}}'; }
FB='READ-ONLY recon: list the hook files'
for ph in explore verify; do
  setstate ".phase=\"$ph\" | .recon_pending=false | .strikes=0"; chk 0 pretool "$(fb "$FB")"; assert ".phase == \"$ph\" and .recon_pending == true"
done
setstate '.phase="done" | .explored=true | .planned=true | .executed=true | .strikes=2 | .recon_pending=false'
chk 0 pretool "$(fb "$FB")"; assert '.phase == "explore" and (.explored|not) and (.planned|not) and (.executed|not) and .strikes == 0 and .recon_pending == true'
# Recon stop advances explore -> plan under recon_pending, and clears it.
chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "plan" and .recon_pending == false'
# Fallback without READ-ONLY, with another model, or in plan, grade and quarantine: denied, no state change.
for ph in explore verify done; do
  setstate ".phase=\"$ph\" | .recon_pending=false"
  chk 2 pretool "$(fb 'review the hooks')"; chk 2 pretool "$(fb 'read-only recon')"
  chk 2 pretool "$(jq -nc --arg p "$FB" '{tool_name:"Agent",tool_input:{subagent_type:"general-purpose",model:"sonnet",prompt:$p}}')"
  chk 2 pretool "$(jq -nc --arg p "$FB" '{tool_name:"Agent",tool_input:{subagent_type:"general-purpose",model:"opus",prompt:$p}}')"
  chk 2 pretool "$(jq -nc --arg p "$FB" '{tool_name:"Agent",tool_input:{subagent_type:"general-purpose",prompt:$p}}')"
  assert '.recon_pending == false'
done
for ph in plan grade quarantine; do
  setstate ".phase=\"$ph\" | .recon_pending=false | .strikes=0"; chk 2 pretool "$(fb "$FB")"; assert ".phase == \"$ph\" and .recon_pending == false"
done
# Recon stop without recon_pending does not advance explore or verify; execute -> verify is unchanged and ignores recon_pending.
setstate '.phase="explore" | .recon_pending=false'; chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "explore"'
setstate '.phase="verify" | .recon_pending=false'; chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "verify"'
setstate '.phase="verify" | .recon_pending=true'; chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "grade" and .recon_pending == false'
setstate '.phase="execute" | .executed=false | .recon_pending=true'; chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "verify" and .executed and .recon_pending == true'
setstate '.phase="execute" | .executed=false | .recon_pending=false'; chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "verify" and .executed'
# A Plan stop in explore does not advance, even with recon_pending true.
setstate '.phase="explore" | .recon_pending=true'; chk 0 subagent-stop "$(stop Plan '')"; assert '.phase == "explore" and .recon_pending == true'
# Child fallback-shaped call: no state change, no recon_pending, no restart (child Agent calls never set state).
for ph in explore verify done; do
  setstate ".phase=\"$ph\" | .recon_pending=false | .explored=false | .planned=false | .executed=false | .strikes=0"
  before=$(cat "$ROUTER_STATE_DIR/s1.json")
  chk 0 pretool '{"agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku","prompt":"READ-ONLY recon"}}'
  n=$((n+1)); [[ $(cat "$ROUTER_STATE_DIR/s1.json") == "$before" ]] || { f=$((f+1)); echo "FAIL child fallback changed state in $ph"; }
done
# Gap A (child callers only, Phase 2): child Agent/Task allowed only for general-purpose|claude with model at or below
# the grade (strikes 0 = haiku, 1 = sonnet, 2+ = opus). Phase-agnostic. Child calls write no state and never take the Gap B path.
childagent2() { # type model|<none> [prompt]
  jq -nc --arg t "$1" --arg m "$2" --arg p "${3-}" '{agent_id:"child",tool_name:"Agent",tool_input:({subagent_type:$t} + (if $m=="<none>" then {} else {model:$m} end) + (if $p=="" then {} else {prompt:$p} end))}'
}
gradeok() { # expected rc for a child Agent call: type model strikes
  local t=$1 m=$2 s=$3 r=9 g
  if [[ $t == general-purpose || $t == claude ]]; then
    case $m in haiku) r=0 ;; sonnet) r=1 ;; opus) r=2 ;; esac
    g=$((s > 2 ? 2 : s))
    if ((r <= g)); then echo 0; return; fi
  fi
  echo 2
}
rawchk() { # expected rc for a payload with no session_id injection
  local exp=$1 payload=$2 rc=0
  bash "$G" pretool <<<"$payload" >/dev/null 2>&1 || rc=$?
  n=$((n+1)); [[ $rc == "$exp" ]] || { f=$((f+1)); echo "FAIL raw expected=$exp got=$rc payload=$payload"; }
}
for ph in explore execute grade done; do
  for strikes in 0 1 2 3; do
    for type in Explore Plan codex:codex-rescue general-purpose claude wrong; do
      for model in haiku sonnet opus unknown; do
        setstate ".phase=\"$ph\" | .strikes=$strikes | .recon_pending=false"
        before=$(cat "$ROUTER_STATE_DIR/s1.json")
        chk "$(gradeok "$type" "$model" "$strikes")" pretool "$(childagent2 "$type" "$model")"
        n=$((n+1)); [[ $(cat "$ROUTER_STATE_DIR/s1.json") == "$before" ]] || { f=$((f+1)); echo "FAIL child Gap A changed state ($ph $type $model strikes=$strikes)"; }
      done
    done
  done
done
# No model, and the Teacher type, are denied for children whatever the grade.
setstate '.phase="grade" | .strikes=3 | .recon_pending=false'
chk 2 pretool "$(childagent2 general-purpose '<none>')"
chk 2 pretool "$(childagent2 claude '<none>')"
chk 2 pretool "$(childagent2 codex:codex-rescue haiku 'READ-ONLY review --wait')"
chk 2 pretool "$(childagent2 general-purpose '')"
# Child fallback-shaped calls (general-purpose + haiku + READ-ONLY) are decided by Gap A only: allowed at grade with no state change.
FBP='READ-ONLY recon: list the hook files'
for ph in explore verify done; do
  setstate ".phase=\"$ph\" | .strikes=0 | .recon_pending=false | .explored=false | .planned=false | .executed=false"
  before=$(cat "$ROUTER_STATE_DIR/s1.json")
  chk 0 pretool "$(childagent2 general-purpose haiku "$FBP")"
  n=$((n+1)); [[ $(cat "$ROUTER_STATE_DIR/s1.json") == "$before" ]] || { f=$((f+1)); echo "FAIL child fallback state change in $ph"; }
done
setstate '.phase="done" | .strikes=2 | .recon_pending=false | .explored=true | .planned=true | .executed=true'
before=$(cat "$ROUTER_STATE_DIR/s1.json")
chk 0 pretool "$(childagent2 general-purpose haiku "$FBP")"
n=$((n+1)); [[ $(cat "$ROUTER_STATE_DIR/s1.json") == "$before" ]] || { f=$((f+1)); echo "FAIL child fallback restarted done"; }
# Above grade or without a model, the same shape is denied by Gap A (not by the Gap B fallback rule).
setstate '.phase="explore" | .strikes=0 | .recon_pending=false'
chk 2 pretool "$(childagent2 general-purpose sonnet "$FBP")"
chk 2 pretool "$(childagent2 general-purpose opus "$FBP")"
chk 2 pretool "$(childagent2 general-purpose '<none>' "$FBP")"
assert '.phase == "explore" and .recon_pending == false and .strikes == 0'
# Session state: no session_id or a missing state file means strikes 0 (haiku only) and writes nothing.
rawchk 0 '{"agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku"}}'
rawchk 2 '{"agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet"}}'
rm -f "$ROUTER_STATE_DIR/childnew.json"
rawchk 0 '{"session_id":"childnew","agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku"}}'
n=$((n+1)); [[ ! -e $ROUTER_STATE_DIR/childnew.json ]] || { f=$((f+1)); echo "FAIL child call created state"; }
rawchk 2 '{"session_id":"childnew","agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet"}}'
n=$((n+1)); [[ ! -e $ROUTER_STATE_DIR/childnew.json ]] || { f=$((f+1)); echo "FAIL child call created state (sonnet)"; }
# Malformed state is denied (fail closed); an invalid session id is treated as missing (strikes 0).
printf '{"strikes":"1"}\n' > "$ROUTER_STATE_DIR/childbad.json"
rawchk 2 '{"session_id":"childbad","agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku"}}'
rawchk 0 '{"session_id":"../x","agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"haiku"}}'
rawchk 2 '{"session_id":"../x","agent_id":"child","tool_name":"Agent","tool_input":{"subagent_type":"general-purpose","model":"sonnet"}}'
# Residual (accepted, Phase 2): a child general-purpose stop is handled like any general-purpose stop; it never sets recon_pending.
setstate '.phase="execute" | .executed=false | .recon_pending=false'
chk 0 subagent-stop '{"session_id":"s1","agent_id":"child","agent_type":"general-purpose"}'; assert '.phase == "verify" and .executed and .recon_pending == false'
setstate '.phase="explore" | .recon_pending=false'
chk 0 subagent-stop '{"session_id":"s1","agent_id":"child","agent_type":"general-purpose"}'; assert '.phase == "explore" and .recon_pending == false'
setstate '.phase="explore" | .recon_pending=true'
chk 0 subagent-stop '{"session_id":"s1","agent_id":"child","agent_type":"general-purpose"}'; assert '.phase == "plan" and .recon_pending == false'
# Task tool name: same child ladder matrix as Agent.
childtask() { childagent2 "$@" | jq -c '.tool_name="Task"'; }
for ph in explore execute grade done; do
  for strikes in 0 1 2 3; do
    for type in Explore Plan codex:codex-rescue general-purpose claude wrong; do
      for model in haiku sonnet opus unknown; do
        setstate ".phase=\"$ph\" | .strikes=$strikes | .recon_pending=false"
        before=$(cat "$ROUTER_STATE_DIR/s1.json")
        chk "$(gradeok "$type" "$model" "$strikes")" pretool "$(childtask "$type" "$model")"
        n=$((n+1)); [[ $(cat "$ROUTER_STATE_DIR/s1.json") == "$before" ]] || { f=$((f+1)); echo "FAIL child Task changed state ($ph $type $model strikes=$strikes)"; }
      done
    done
  done
done
setstate '.phase="grade" | .strikes=3 | .recon_pending=false'
chk 2 pretool "$(childtask general-purpose '<none>')"; chk 2 pretool "$(childtask codex:codex-rescue haiku 'READ-ONLY review')"
setstate '.phase="explore" | .strikes=0 | .recon_pending=false'
chk 2 pretool "$(childtask general-purpose sonnet 'READ-ONLY recon')"; chk 0 pretool "$(childtask general-purpose haiku 'READ-ONLY recon')"
# Overflow-safe grade: 1e100 / huge integer strikes clamp to opus; small ints keep their grade; fractional/negative deny.
for big in 1e100 99999999999999999999999999 1e400; do
  for tn in Agent Task; do
    setstate ".phase=\"grade\" | .strikes=$big | .recon_pending=false"
    for tool in $tn; do
      chk 0 pretool "$(childagent2 general-purpose opus | jq -c --arg t "$tool" '.tool_name=$t')"
      chk 0 pretool "$(childagent2 claude sonnet | jq -c --arg t "$tool" '.tool_name=$t')"
      chk 0 pretool "$(childagent2 general-purpose haiku | jq -c --arg t "$tool" '.tool_name=$t')"
      chk 2 pretool "$(childagent2 Plan haiku | jq -c --arg t "$tool" '.tool_name=$t')"
      chk 2 pretool "$(childagent2 general-purpose unknown | jq -c --arg t "$tool" '.tool_name=$t')"
    done
  done
done
for sm in 0 1 2; do
  setstate ".phase=\"grade\" | .strikes=$sm"
  chk "$(gradeok general-purpose opus $sm)" pretool "$(childagent2 general-purpose opus)"
  chk "$(gradeok general-purpose sonnet $sm)" pretool "$(childtask general-purpose sonnet)"
done
setstate '.phase="grade" | .strikes=1.5'; chk 2 pretool "$(childagent2 general-purpose haiku)"
setstate '.phase="grade" | .strikes=-1'; chk 2 pretool "$(childagent2 general-purpose haiku)"
setstate '.strikes=0'
# Residual child general-purpose stop in verify: like any general-purpose stop; advances only while recon_pending; never sets it.
setstate '.phase="verify" | .recon_pending=false'
chk 0 subagent-stop '{"session_id":"s1","agent_id":"child","agent_type":"general-purpose"}'; assert '.phase == "verify" and .recon_pending == false'
setstate '.phase="verify" | .recon_pending=true'
chk 0 subagent-stop '{"session_id":"s1","agent_id":"child","agent_type":"general-purpose"}'; assert '.phase == "grade" and .recon_pending == false'
setstate '.phase="explore" | .strikes=0 | .recon_pending=false'
# Reset, phase and session-start clear recon_pending; state without the field stays valid.
setstate '.recon_pending=true'; chk 0 reset '{}'; assert '.recon_pending == false'
setstate '.recon_pending=true | .phase="execute" | .plan_phase="rp-a"'; bash "$G" phase rp-b <<<'{"session_id":"s1"}' >/dev/null 2>&1; assert '.plan_phase == "rp-b" and .recon_pending == false'
setstate '.recon_pending=true'; chk 0 session-start '{"session_id":"s1"}'; assert '.recon_pending == false and .phase == "explore"'
setstate 'del(.recon_pending) | .phase="explore"'; chk 0 subagent-stop "$(stop Explore '')"; assert '.phase == "plan" and .explored'
setstate '.phase="explore" | .recon_pending="yes"'; chk 2 pretool "$(agent Explore haiku)"
# phase always clears recon_pending, including the same-label no-op path; no-op keeps strikes/phase; quarantine still refuses.
setstate '.recon_pending=true | .phase="verify" | .plan_phase="rp-a" | .strikes=2'; bash "$G" phase rp-a <<<'{"session_id":"s1"}' >/dev/null 2>&1; assert '.plan_phase == "rp-a" and .recon_pending == false and .strikes == 2 and .phase == "verify"'
setstate '.recon_pending=true | .phase="quarantine" | .plan_phase="rp-a"'; bash "$G" phase rp-a <<<'{"session_id":"s1"}' >/dev/null 2>&1; assert '.phase == "quarantine" and .recon_pending == true'
# recon_pending present as null (or any non-boolean) is invalid state; absent stays valid.
setstate '.phase="explore" | .recon_pending=null'; chk 2 pretool "$(agent Explore haiku)"
setstate '.phase="explore" | .recon_pending=null'; chk 2 subagent-stop "$(stop Explore '')"; assert '.phase == "explore"'
setstate '.phase="explore" | .recon_pending=null'; chk 2 reset '{}'
setstate '.phase="explore" | .recon_pending=null | .plan_phase="x"'; bash "$G" phase y <<<'{"session_id":"s1"}' >/dev/null 2>&1; assert '.plan_phase == "x"'
setstate 'del(.recon_pending) | .phase="explore"'; chk 0 pretool "$(agent Explore haiku)"
setstate '.phase="explore" | .recon_pending=false'
printf '{' > "$ROUTER_STATE_DIR/s1.json"; chk 2 pretool "$(agent Explore haiku)"
chk 2 reset '{}'
mkdir -p "$T/repo/.claude"; printf 'tier-1\n' > "$T/repo/.claude/repo-tier"
G=$(realpath "$G")
chk 0 session-start "$(jq -nc --arg cwd "$T/repo" '{session_id:"tier-session",cwd:$cwd}')"
n=$((n+1)); jq -e ' .repo_tier == "tier-1" and .session_id == "tier-session"' "$ROUTER_STATE_DIR/tier-session.json" >/dev/null || { f=$((f+1)); echo "FAIL tier"; }
chk 0 session-start '{"session_id":"s2"}'
mkdir "$T/nojq"; ln -s "$(command -v bash)" "$T/nojq/bash"
PATH="$T/nojq" bash "$G" pretool <<<'{}' >/dev/null 2>&1; rc=$?; n=$((n+1)); [[ $rc == 2 ]] || { f=$((f+1)); echo 'FAIL missing jq'; }
# Session isolation, lazy initialization, validation, cleanup, and concurrency.
rm -f "$ROUTER_STATE_DIR/lazy.json"
chk 0 pretool '{"session_id":"lazy","tool_name":"Agent","tool_input":{"subagent_type":"Explore","model":"haiku"}}'
n=$((n+1)); jq -e '.phase == "explore" and .session_id == "lazy"' "$ROUTER_STATE_DIR/lazy.json" >/dev/null || { f=$((f+1)); echo 'FAIL lazy init'; }
bash "$G" pretool <<<'{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","model":"haiku"}}' >/dev/null 2>&1; rc=$?; n=$((n+1)); [[ $rc == 2 ]] || { f=$((f+1)); echo 'FAIL missing sid'; }
for sid in '' '../bad'  'bad.sid' "$(printf 'x%.0s' {1..129})"; do
  payload=$(jq -nc --arg sid "$sid" '{session_id:$sid,tool_name:"Agent",tool_input:{subagent_type:"Explore",model:"haiku"}}')
  bash "$G" pretool <<<"$payload" >/dev/null 2>&1; rc=$?; n=$((n+1)); [[ $rc == 2 ]] || { f=$((f+1)); echo 'FAIL invalid sid'; }
done
bash "$G" pretool <<<'{"session_id":"perf","tool_name":"Read"}' >/dev/null 2>&1; rc=$?; n=$((n+1)); [[ $rc == 0 ]] || { f=$((f+1)); echo 'FAIL non-gated missing sid'; }
chk 0 session-start '{"session_id":"isolated"}'
chk 0 subagent-stop '{"session_id":"isolated","agent_type":"Explore"}'
n=$((n+1)); jq -e '.phase == "plan"' "$ROUTER_STATE_DIR/isolated.json" >/dev/null && jq -e '.phase == "explore"' "$ROUTER_STATE_DIR/lazy.json" >/dev/null || { f=$((f+1)); echo 'FAIL isolation'; }
printf '{}' > "$ROUTER_STATE_DIR/old.json"; touch -d '30 days ago 2 minutes ago' "$ROUTER_STATE_DIR/old.json"
chk 0 session-start '{"session_id":"cleanup"}'
n=$((n+1)); [[ ! -e $ROUTER_STATE_DIR/old.json && -e $ROUTER_STATE_DIR/lazy.json ]] || { f=$((f+1)); echo 'FAIL cleanup'; }
for i in {1..20}; do bash "$G" pretool <<<'{"session_id":"race","tool_name":"Agent","tool_input":{"subagent_type":"Explore","model":"haiku"}}' >/dev/null 2>&1 & done
race_fail=0; for job in $(jobs -p); do wait "$job" || race_fail=1; done
n=$((n+1)); [[ $race_fail == 0 ]] && jq -e '.phase == "explore" and .session_id == "race"' "$ROUTER_STATE_DIR/race.json" >/dev/null || { f=$((f+1)); echo 'FAIL concurrent init'; }
mkdir -p "$T/home"
env -u ROUTER_STATE_DIR HOME="$T/home" bash "$G" reset <<<'{"session_id":"home"}' >/dev/null 2>&1; rc=$?
n=$((n+1)); [[ $rc == 0 ]] && jq -e '.session_id == "home"' "$T/home/.claude/state/router/home.json" >/dev/null || { f=$((f+1)); echo 'FAIL home default'; }
# Gap C (Phase 3): durable quarantine marker at $ROUTER_STATE_DIR/quarantine/<sha256 of canonical git root>.json.
# Marker is authoritative for main-thread Agent/Task; reset removes the cwd marker before resetting state.
rm -rf "$ROUTER_STATE_DIR/quarantine"
QR=$T/qrepo; mkdir -p "$QR/sub"; git -C "$QR" init -q; QR2=$T/qrepo2; mkdir -p "$QR2"; git -C "$QR2" init -q
QRN=$T/qnogit; mkdir -p "$QRN"
QK=$(printf '%s' "$(cd -P "$QR" && pwd -P)" | sha256sum | cut -d' ' -f1)
QK2=$(printf '%s' "$(cd -P "$QR2" && pwd -P)" | sha256sum | cut -d' ' -f1)
mcount() { find "$ROUTER_STATE_DIR/quarantine" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l; }
ustop() { jq -nc --arg c "$1" --arg s "$2" --arg v "$3" '{session_id:$s,cwd:$c,agent_type:"codex:codex-rescue",last_assistant_message:$v}'; }
mainagent() { jq -nc --arg c "$1" --arg s "$2" '{session_id:$s,cwd:$c,tool_name:"Agent",tool_input:{subagent_type:"Explore",model:"haiku"}}'; }
mainbash() { jq -nc --arg c "$1" --arg s "$2" '{session_id:$s,cwd:$c,tool_name:"Bash",tool_input:{command:"git status"}}'; }
sinit() { chk 0 session-start "$(jq -nc --arg c "$2" --arg s "$1" '{session_id:$s,cwd:$c}')"; }
grade_to() { # sid cwd: fresh session at grade with strikes 2 (the next FAIL quarantines)
  sinit "$1" "$2"; jq '.phase="grade" | .strikes=2 | .executed=true' "$ROUTER_STATE_DIR/$1.json" > "$T/g" && mv "$T/g" "$ROUTER_STATE_DIR/$1.json"
}
has_sid() { n=$((n+1)); jq -e "$2" "$ROUTER_STATE_DIR/$1.json" >/dev/null 2>&1 || { f=$((f+1)); echo "FAIL gap C state $1: $2"; }; }
# (a) a non-quarantining FAIL writes no marker; the 3rd FAIL writes one marker named by the canonical root key.
sinit a0 "$QR2"; jq '.phase="grade" | .strikes=0' "$ROUTER_STATE_DIR/a0.json" > "$T/g" && mv "$T/g" "$ROUTER_STATE_DIR/a0.json"
chk 0 subagent-stop "$(ustop "$QR2" a0 'VERDICT: FAIL')"; has_sid a0 '.phase == "execute" and .strikes == 1'
n=$((n+1)); [[ $(mcount) == 0 ]] || { f=$((f+1)); echo 'FAIL marker written without quarantine'; }
grade_to a1 "$QR"; chk 0 subagent-stop "$(ustop "$QR" a1 'VERDICT: FAIL')"; has_sid a1 '.phase == "quarantine" and .strikes == 3'
n=$((n+1)); [[ $(mcount) == 1 && -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo "FAIL marker name count=$(mcount)"; }
n=$((n+1)); jq -e '.session_id == "a1" and (.timestamp|type) == "string" and (.repo_root|type) == "string"' "$ROUTER_STATE_DIR/quarantine/$QK.json" >/dev/null || { f=$((f+1)); echo 'FAIL marker json'; }
# A stop on an already-quarantined state writes no marker (removed marker must not reappear).
rm -f "$ROUTER_STATE_DIR/quarantine/$QK.json"; chk 0 subagent-stop "$(ustop "$QR" a1 'VERDICT: FAIL')"
n=$((n+1)); [[ ! -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo 'FAIL no-op stop wrote marker'; }
has_sid a1 '.phase == "quarantine"'
# Re-quarantine a1 (writes the marker again) for the cases below.
grade_to a1 "$QR"; chk 0 subagent-stop "$(ustop "$QR" a1 'VERDICT: FAIL')"; n=$((n+1)); [[ -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo 'FAIL re-quarantine marker'; }
# (b) every equivalent path of the repo shares its marker: session-start and pretool init both start quarantined.
ln -s "$QR" "$T/qlink"
i=0; for v in "$QR/sub" "$QR/" "$QR/." "$QR/sub/.." "$T/qlink" "$T/qlink/sub/"; do
  i=$((i+1)); sinit "b$i" "$v"; has_sid "b$i" '.phase == "quarantine" and .strikes == 3 and .session_id == "b'"$i"'"'
done
rm -f "$ROUTER_STATE_DIR/p1.json"; chk 2 pretool "$(mainagent "$T/qlink/sub" p1)"; has_sid p1 '.phase == "quarantine" and .strikes == 3'
# (c) a different repo is unaffected.
sinit c1 "$QR2"; has_sid c1 '.phase == "explore"'; chk 0 pretool "$(mainagent "$QR2" c1)"
# (d) marker is authoritative: a non-quarantined session in the marked repo is denied main-thread Agent, Bash still allowed.
sinit d1 "$QR2"; chk 2 pretool "$(mainagent "$QR" d1)"; chk 0 pretool "$(mainbash "$QR" d1)"; has_sid d1 '.phase == "explore"'
# (e) session-start never overwrites a quarantined state, from any cwd.
cp "$ROUTER_STATE_DIR/a1.json" "$T/a1.before"; sinit a1 "$QR2"; sinit a1 "$QR"
n=$((n+1)); cmp -s "$T/a1.before" "$ROUTER_STATE_DIR/a1.json" || { f=$((f+1)); echo 'FAIL session-start overwrote quarantine'; }
# (f) session ids cannot name a marker: 'quarantine' is a top-level file, 'quarantine-<key>' is a top-level file.
cp "$ROUTER_STATE_DIR/quarantine/$QK.json" "$T/mk.before"
sinit quarantine "$QR2"; sinit "quarantine-$QK" "$QR"; has_sid "quarantine-$QK" '.phase == "quarantine"'
chk 0 reset "$(jq -nc --arg c "$QR2" --arg s "quarantine-$QK" '{session_id:$s,cwd:$c}')"
n=$((n+1)); cmp -s "$T/mk.before" "$ROUTER_STATE_DIR/quarantine/$QK.json" || { f=$((f+1)); echo 'FAIL session id touched marker'; }
# (g) cleanup keeps a marker older than 30 days and still removes an old top-level state.
touch -d '60 days ago' "$ROUTER_STATE_DIR/quarantine/$QK.json"; printf '{}' > "$ROUTER_STATE_DIR/oldg.json"; touch -d '60 days ago' "$ROUTER_STATE_DIR/oldg.json"
sinit g1 "$QR2"; n=$((n+1)); [[ -e $ROUTER_STATE_DIR/quarantine/$QK.json && ! -e $ROUTER_STATE_DIR/oldg.json ]] || { f=$((f+1)); echo 'FAIL cleanup vs marker'; }
# (g2) cleanup never deletes an old quarantined state; an old non-quarantined one is still deleted.
cp "$ROUTER_STATE_DIR/a1.json" "$ROUTER_STATE_DIR/oldq.json"; touch -d '60 days ago' "$ROUTER_STATE_DIR/oldq.json"
jq -nc '{phase:"explore",explored:false,planned:false,executed:false,repo_tier:"unknown",strikes:0,session_id:"oldx"}' > "$ROUTER_STATE_DIR/oldx.json"; touch -d '60 days ago' "$ROUTER_STATE_DIR/oldx.json"
sinit g2 "$QR2"; n=$((n+1)); [[ -e $ROUTER_STATE_DIR/oldq.json && ! -e $ROUTER_STATE_DIR/oldx.json ]] || { f=$((f+1)); echo 'FAIL cleanup vs old quarantined state'; }
rm -f "$ROUTER_STATE_DIR/oldq.json"
# (g3) per-repo lock file lives at quarantine/<key>.lock and is created by a quarantining stop; reset also works afterwards.
n=$((n+1)); [[ -e $ROUTER_STATE_DIR/quarantine/$QK.lock ]] || { f=$((f+1)); echo 'FAIL repo lock file'; }
# (g4) non-git cwd fallback still keys on the cwd itself.
QKN=$(printf '%s' "$(cd -P "$QRN" && pwd -P)" | sha256sum | cut -d' ' -f1)
grade_to ng1 "$QRN"; chk 0 subagent-stop "$(ustop "$QRN" ng1 'VERDICT: FAIL')"
n=$((n+1)); [[ -e $ROUTER_STATE_DIR/quarantine/$QKN.json ]] || { f=$((f+1)); echo 'FAIL non-git marker'; }
rm -f "$ROUTER_STATE_DIR/quarantine/$QKN.json"
# (h) marker write failure on the 3rd FAIL fails closed: exit 2, state unchanged at grade.
rm -rf "$ROUTER_STATE_DIR/quarantine"; : > "$ROUTER_STATE_DIR/quarantine"
grade_to h1 "$QR"; chk 2 subagent-stop "$(ustop "$QR" h1 'VERDICT: FAIL')"; has_sid h1 '.phase == "grade" and .strikes == 2'
rm -f "$ROUTER_STATE_DIR/quarantine"; mkdir "$ROUTER_STATE_DIR/quarantine"
# (i) reset order: an unremovable marker leaves the state quarantined (skipped as root, where chmod does not block).
grade_to i1 "$QR"; chk 0 subagent-stop "$(ustop "$QR" i1 'VERDICT: FAIL')"; has_sid i1 '.phase == "quarantine"'
if [[ $(id -u) != 0 ]]; then
  chmod 0555 "$ROUTER_STATE_DIR/quarantine"
  (cd "$QR" && bash "$G" reset --session i1 </dev/null >/dev/null 2>&1); rc=$?
  n=$((n+1)); [[ $rc != 0 && -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo "FAIL unremovable marker rc=$rc"; }
  has_sid i1 '.phase == "quarantine"'
  chmod 0755 "$ROUTER_STATE_DIR/quarantine"
fi
# (i2) reset with NO prior state and an unremovable marker: non-zero and no state file created.
if [[ $(id -u) != 0 ]]; then
  grade_to i3 "$QR"; chk 0 subagent-stop "$(ustop "$QR" i3 'VERDICT: FAIL')"
  chmod 0555 "$ROUTER_STATE_DIR/quarantine"
  (cd "$QR" && bash "$G" reset --session i2 </dev/null >/dev/null 2>&1); rc=$?
  n=$((n+1)); [[ $rc != 0 && ! -e $ROUTER_STATE_DIR/i2.json && -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo "FAIL reset created state on marker failure rc=$rc"; }
  chmod 0755 "$ROUTER_STATE_DIR/quarantine"
fi
# (j) reset from inside the repo (including a subdirectory) clears marker and state.
(cd "$QR/sub" && bash "$G" reset --session i1 </dev/null >/dev/null 2>&1); rc=$?
n=$((n+1)); [[ $rc == 0 && ! -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo "FAIL inside reset rc=$rc"; }
has_sid i1 '.phase == "explore" and .strikes == 0 and (.recon_pending // false) == false'
# (k) reset from another repo clears that session's state but leaves the marker, which still blocks the marked repo.
grade_to k1 "$QR"; chk 0 subagent-stop "$(ustop "$QR" k1 'VERDICT: FAIL')"; has_sid k1 '.phase == "quarantine"'
(cd "$QR2" && bash "$G" reset --session k1 </dev/null >/dev/null 2>&1); rc=$?
n=$((n+1)); [[ $rc == 0 && -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo "FAIL other-repo reset rc=$rc"; }
has_sid k1 '.phase == "explore" and .strikes == 0'
rm -f "$ROUTER_STATE_DIR/k2.json"; chk 2 pretool "$(mainagent "$QR" k2)"; has_sid k2 '.phase == "quarantine"'
# (l) phase is refused in the marked repo (marker present, state not quarantined).
sinit l1 "$QR2"; n=$((n+1)); (cd "$QR" && bash "$G" phase fresh-label --session l1 </dev/null >/dev/null 2>&1); rc=$?
[[ $rc == 2 ]] || { f=$((f+1)); echo "FAIL phase accepted in marked repo rc=$rc"; }
# (n) init of a missing state reads the marker under the repo lock (6a): while the repo lock is held (as by a reset),
# pretool init blocks; if the marker is removed before the lock is released, the new state starts explore, not quarantine.
n=$((n+1)); [[ -e $ROUTER_STATE_DIR/quarantine/$QK.json ]] || { f=$((f+1)); echo 'FAIL (n) precondition marker'; }
rm -f "$ROUTER_STATE_DIR/n1.json" "$ROUTER_STATE_DIR/n2.json"
exec 6>"$ROUTER_STATE_DIR/quarantine/$QK.lock"; flock -x 6
# Children get fd 6 closed (6>&-): an inherited copy would keep the test's lock held and deadlock them.
bash "$G" pretool <<<"$(mainagent "$QR" n1)" >/dev/null 2>&1 6>&- & npid=$!
bash "$G" session-start <<<"$(jq -nc --arg c "$QR" '{session_id:"n2",cwd:$c}')" >/dev/null 2>&1 6>&- & npid2=$!
sleep 0.5
n=$((n+1)); [[ ! -e $ROUTER_STATE_DIR/n1.json && ! -e $ROUTER_STATE_DIR/n2.json ]] || { f=$((f+1)); echo 'FAIL (n) init did not wait for repo lock'; }
cp "$ROUTER_STATE_DIR/quarantine/$QK.json" "$T/mk.n"; rm -f "$ROUTER_STATE_DIR/quarantine/$QK.json"; exec 6>&-
wait "$npid"; rc=$?; wait "$npid2"; rc2=$?
n=$((n+1)); [[ $rc == 0 && $rc2 == 0 ]] || { f=$((f+1)); echo "FAIL (n) init rc=$rc/$rc2"; }
has_sid n1 '.phase == "explore" and .strikes == 0'; has_sid n2 '.phase == "explore" and .strikes == 0'
mv "$T/mk.n" "$ROUTER_STATE_DIR/quarantine/$QK.json"
# Sequential: with the marker back, a new init starts quarantined again.
rm -f "$ROUTER_STATE_DIR/n3.json"; chk 2 pretool "$(mainagent "$QR" n3)"; has_sid n3 '.phase == "quarantine" and .strikes == 3'
# (o) cleanup re-checks each old state under its session lock (flock -n): a locked file is skipped, an old unlocked
# non-quarantined file is deleted, an old quarantined file is kept.
oldst() { jq -nc --arg s "$1" --arg p "$2" '{phase:$p,explored:false,planned:false,executed:false,repo_tier:"unknown",strikes:0,session_id:$s}' > "$ROUTER_STATE_DIR/$1.json"; touch -d '60 days ago' "$ROUTER_STATE_DIR/$1.json"; }
oldst olocked explore; oldst ofree explore; oldst oquar quarantine
exec 6>"$ROUTER_STATE_DIR/olocked.lock"; flock -x 6
sinit o1 "$QR2" 6>&-
n=$((n+1)); [[ -e $ROUTER_STATE_DIR/olocked.json ]] || { f=$((f+1)); echo 'FAIL (o) cleanup deleted a locked state'; }
n=$((n+1)); [[ ! -e $ROUTER_STATE_DIR/ofree.json ]] || { f=$((f+1)); echo 'FAIL (o) cleanup kept an old unlocked state'; }
n=$((n+1)); [[ -e $ROUTER_STATE_DIR/oquar.json ]] || { f=$((f+1)); echo 'FAIL (o) cleanup deleted an old quarantined state'; }
exec 6>&-
# Once the lock is free, the old non-quarantined file is deleted on the next session-start; the quarantined one stays.
sinit o2 "$QR2"
n=$((n+1)); [[ ! -e $ROUTER_STATE_DIR/olocked.json && -e $ROUTER_STATE_DIR/oquar.json ]] || { f=$((f+1)); echo 'FAIL (o) cleanup after unlock'; }
rm -f "$ROUTER_STATE_DIR/oquar.json"
# (m) legacy state without recon_pending and without a marker stays valid.
jq -nc '{phase:"explore",explored:false,planned:false,executed:false,repo_tier:"unknown",strikes:0,session_id:"m1"}' > "$ROUTER_STATE_DIR/m1.json"
chk 0 pretool "$(mainagent "$QR2" m1)"; chk 0 subagent-stop '{"session_id":"m1","agent_type":"Explore"}'; has_sid m1 '.phase == "plan" and .explored == true'
rm -rf "$ROUTER_STATE_DIR/quarantine"
# Teacher verdict from the transcript SubagentHandback (issue #16): last_assistant_message empty unless noted.
userrec() { jq -nc '{type:"user",message:{role:"user",content:"go"}}'; }
hbrec() { jq -nc --arg m "$1" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:"done"},{type:"tool_use",name:"SubagentHandback",input:{message:$m}}]}}'; }
txtrec() { jq -nc --arg m "$1" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$m}]}}'; }
tstop() { jq -nc --arg m "$1" --arg p "$2" '{session_id:"s1",agent_type:"codex:codex-rescue",last_assistant_message:$m,agent_transcript_path:$p}'; }
rm -f "$ROUTER_STATE_DIR/s1.json"; chk 0 session-start '{"session_id":"s1"}'
export ROUTER_TRANSCRIPT_ROOT=$T/proj; TR=$ROUTER_TRANSCRIPT_ROOT/tr; mkdir -p "$TR"
{ userrec; hbrec $'analysis\nVERDICT: PASS'; } > "$TR/pass.jsonl"
{ userrec; hbrec $'notes\nVERDICT: FAIL'; } > "$TR/fail.jsonl"
{ userrec; hbrec $'VERDICT: PASS\r\n\n  \n'; } > "$TR/crlf.jsonl"
{ userrec; txtrec 'VERDICT: PASS'; } > "$TR/nohb.jsonl"
{ userrec; hbrec 'VERDICT: PASS'; hbrec $'later notes, no verdict'; } > "$TR/earlier.jsonl"
{ hbrec 'VERDICT: FAIL'; userrec; hbrec 'VERDICT: PASS'; } > "$TR/lastwins.jsonl"
{ userrec; hbrec 'VERDICT: FAIL'; hbrec 'VERDICT: PASS  '; } > "$TR/trailing.jsonl"
{ userrec; jq -nc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:5}}]}}'; } > "$TR/nonstring.jsonl"
printf 'not json\n{"truncated":\n' > "$TR/garbage.jsonl"; : > "$TR/empty.jsonl"; mkdir -p "$TR/dir.jsonl"
tv() { setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(tstop "$1" "$2")"; }
tv '' "$TR/pass.jsonl"; assert '.phase == "done" and .strikes == 0'
tv '' "$TR/fail.jsonl"; assert '.phase == "execute" and .strikes == 1 and (.executed|not)'
tv '' "$TR/crlf.jsonl"; assert '.phase == "done"'
tv '' "$TR/lastwins.jsonl"; assert '.phase == "done"'
tv '' "$TR/nohb.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/earlier.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/trailing.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/nonstring.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/garbage.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/empty.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/dir.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/missing.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' ''; assert '.phase == "grade" and .strikes == 0'
hbbig() { { head -c "$1" /dev/zero | tr '\0' 'y'; printf '\n%s' "$2"; } | jq -Rsc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:.}}]}}'; }
# Hardening: bounded read, last handback wins even when non-string, validated token only, path guard.
{ userrec; hbrec 'VERDICT: PASS'; jq -nc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{message:["VERDICT: PASS"]}}]}}'; } > "$TR/lastnonstr.jsonl"
{ userrec; hbrec 'VERDICT: PASS'; jq -nc '{type:"assistant",message:{role:"assistant",content:[{type:"tool_use",name:"SubagentHandback",input:{}}]}}'; } > "$TR/lastnomsg.jsonl"
{ head -c 3000000 /dev/zero | tr '\0' 'x'; echo; userrec; hbrec 'VERDICT: PASS'; } > "$TR/bigprefix.jsonl"
{ hbrec 'VERDICT: PASS'; head -c 3000000 /dev/zero | tr '\0' 'x'; echo; } > "$TR/bigsuffix.jsonl"
{ userrec; hbbig 200000 'VERDICT: FAIL'; } > "$TR/hugefail.jsonl"
{ userrec; hbbig 200000 'VERDICT: PASS'; } > "$TR/hugepass.jsonl"
{ userrec; hbbig 300000 ''; } > "$TR/hugenoverdict.jsonl"
mkfifo "$TR/fifo.jsonl"
mkdir -p "$T/outside"; { userrec; hbrec 'VERDICT: PASS'; } > "$T/outside/pass.jsonl"
ln -s "$T/outside/pass.jsonl" "$TR/link.jsonl"
tv '' "$TR/lastnonstr.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/lastnomsg.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/bigprefix.jsonl"; assert '.phase == "done"'
tv '' "$TR/bigsuffix.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/hugefail.jsonl"; assert '.phase == "execute" and .strikes == 1'
tv '' "$TR/hugepass.jsonl"; assert '.phase == "done"'
tv '' "$TR/hugenoverdict.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/fifo.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$T/outside/pass.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/link.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/../tr/pass.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/../../outside/pass.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "tr/pass.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$ROUTER_TRANSCRIPT_ROOT"; assert '.phase == "grade" and .strikes == 0'
# Default root is $HOME/.claude/projects when the override is unset.
mkdir -p "$T/home/.claude/projects"; cp "$TR/pass.jsonl" "$T/home/.claude/projects/p.jsonl"
setstate '.phase="grade" | .strikes=0'; (unset ROUTER_TRANSCRIPT_ROOT; HOME=$T/home chk 0 subagent-stop "$(tstop '' "$T/home/.claude/projects/p.jsonl")"); assert '.phase == "done"'
setstate '.phase="grade" | .strikes=0'; (unset ROUTER_TRANSCRIPT_ROOT; HOME=$T/home chk 0 subagent-stop "$(tstop '' "$TR/pass.jsonl")"); assert '.phase == "grade" and .strikes == 0'
# Newline/CR in the path: rejected outright (no-op), even when the newline-stripped name is a valid in-root PASS transcript
# and even when a file with the exact newline-bearing name exists in the root with a PASS verdict.
cp "$TR/pass.jsonl" "$TR/nlpass.jsonl"; cp "$TR/pass.jsonl" "$TR/nlpass.jsonl"$'\n'
cp "$TR/pass.jsonl" "$TR/emb"$'\n'"ed.jsonl"; cp "$TR/pass.jsonl" "$TR/emb"; cp "$TR/pass.jsonl" "$TR/cr.jsonl"$'\r'
tv '' "$TR/nlpass.jsonl"$'\n'; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/pass.jsonl"$'\n'; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/pass.jsonl"$'\n\n'; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/emb"$'\n'"ed.jsonl"; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/cr.jsonl"$'\r'; assert '.phase == "grade" and .strikes == 0'
tv '' "$TR/fail.jsonl"$'\n'; assert '.phase == "grade" and .strikes == 0'
# Root with a trailing newline is rejected too (realpath output is compared with a sentinel, never stripped).
setstate '.phase="grade" | .strikes=0'; (ROUTER_TRANSCRIPT_ROOT=$ROUTER_TRANSCRIPT_ROOT$'\n' chk 0 subagent-stop "$(tstop '' "$TR/pass.jsonl")"); assert '.phase == "grade" and .strikes == 0'
# Still-passing in-root happy paths after the newline cases (same files, clean names).
tv '' "$TR/nlpass.jsonl"; assert '.phase == "done" and .strikes == 0'
tv '' "$TR/emb"; assert '.phase == "done" and .strikes == 0'
tv '' "$TR/fail.jsonl"; assert '.phase == "execute" and .strikes == 1'
# A message with an exact verdict never reads the transcript (a FIFO would hang a read; -f also rejects it, so use a sentinel).
tv 'VERDICT: PASS' "$TR/fail.jsonl"; assert '.phase == "done"'
rm -f "$TR/fifo.jsonl"
# Message verdict on the last non-blank line is used as before; a non-verdict last line falls back to the transcript.
tv 'VERDICT: FAIL' "$TR/pass.jsonl"; assert '.phase == "execute" and .strikes == 1'
tv 'VERDICT: PASS' ''; assert '.phase == "done"'
tv $'VERDICT: PASS\nthanks' "$TR/fail.jsonl"; assert '.phase == "execute" and .strikes == 1'
# Only Teacher stops in grade use the transcript.
setstate '.phase="grade" | .strikes=0'; chk 0 subagent-stop "$(jq -nc --arg p "$TR/pass.jsonl" '{session_id:"s1",agent_type:"Plan",last_assistant_message:"",agent_transcript_path:$p}')"; assert '.phase == "grade" and .strikes == 0'
setstate '.phase="plan" | .planned=false | .explored=true'; chk 0 subagent-stop "$(jq -nc --arg p "$TR/pass.jsonl" '{session_id:"s1",agent_type:"codex:codex-rescue",last_assistant_message:"",agent_transcript_path:$p}')"; assert '.phase == "plan" and (.planned|not)'
# Stderr note: printed for a grade Teacher stop without a verdict, not after a PASS.
n=$((n+1)); setstate '.phase="grade" | .strikes=0'; bash "$G" subagent-stop <<<"$(tstop '' "$TR/nohb.jsonl")" 2>&1 >/dev/null | grep -q 'yielded no VERDICT' || { f=$((f+1)); echo 'FAIL no-verdict stderr note missing'; }
n=$((n+1)); setstate '.phase="grade" | .strikes=0'; if bash "$G" subagent-stop <<<"$(tstop '' "$TR/pass.jsonl")" 2>&1 >/dev/null | grep -q 'yielded no VERDICT'; then f=$((f+1)); echo 'FAIL stderr note after PASS'; fi
note() { setstate '.phase="grade" | .strikes=0'; bash "$G" subagent-stop <<<"$1" 2>&1 >/dev/null; }
nchk() { n=$((n+1)); grep -q -- "$2" <<<"$1" || { f=$((f+1)); echo "FAIL note missing: $2"; }; }
for t in 'codex:codex-rescue ' 'Codex:codex-rescue' 'codex:codex-rescue2' 'codex-rescue' ''; do
  o=$(note "$(jq -nc --arg t "$t" '{session_id:"s1",agent_type:$t,last_assistant_message:"VERDICT: PASS"}')")
  nchk "$o" 'case=agent-type-mismatch'; assert '.phase == "grade" and .strikes == 0'
done
o=$(note "$(stop codex:codex-rescue 'looks good, VERDICT: PASS.')"); nchk "$o" 'case=message-no-verdict'; assert '.phase == "grade" and .strikes == 0'
o=$(note "$(tstop '' "$TR/nohb.jsonl")"); nchk "$o" 'case=transcript-fallback-empty'; assert '.phase == "grade" and .strikes == 0'
n=$((n+1)); o=$(note "$(stop codex:codex-rescue 'VERDICT: PASS')"); [[ -z $o ]] || { f=$((f+1)); echo 'FAIL note on recognized verdict'; }
n=$((n+1)); setstate '.phase="plan"'; o=$(bash "$G" subagent-stop <<<"$(stop Plan '')" 2>&1 >/dev/null); [[ $o != *grade-phase* ]] || { f=$((f+1)); echo 'FAIL grade note outside grade'; }
# Plan-phase fallback (conductor-engine#27): general-purpose opus with READ-ONLY, main thread only, plan phase only.
pfb() { jq -nc --arg m "$1" --arg t "$2" --arg p "${3-}" '{tool_name:"Agent",tool_input:{subagent_type:$t,model:$m,prompt:$p}}'; }
PFB='READ-ONLY plan: outline the change'
setstate '.phase="plan" | .recon_pending=false | .planned=false | .strikes=0'
chk 0 pretool "$(pfb opus general-purpose "$PFB")"; assert '.phase == "plan" and .recon_pending == true and (.planned|not)'
for c in "opus general-purpose no marker here" "opus general-purpose read-only plan" "sonnet general-purpose $PFB" "haiku general-purpose $PFB" "opus claude $PFB"; do
  setstate '.phase="plan" | .recon_pending=false'; chk 2 pretool "$(pfb "${c%% *}" "$(cut -d' ' -f2 <<<"$c")" "${c#* * }")"; assert '.phase == "plan" and .recon_pending == false'
done
setstate '.phase="plan" | .recon_pending=false'; chk 2 pretool "$(jq -nc --arg p "$PFB" '{tool_name:"Agent",tool_input:{subagent_type:"general-purpose",prompt:$p}}')"; assert '.phase == "plan" and .recon_pending == false'
for ph in grade quarantine execute explore; do
  setstate ".phase=\"$ph\" | .recon_pending=false | .strikes=0"; chk 2 pretool "$(pfb opus general-purpose "$PFB")"; assert ".phase == \"$ph\" and .recon_pending == false"
done
setstate '.phase="plan" | .recon_pending=false'; chk 2 pretool "$(jq -c '.agent_id="child"' <<<"$(pfb opus general-purpose "$PFB")")"; assert '.phase == "plan" and .recon_pending == false'
setstate '.phase="plan" | .recon_pending=true | .planned=false'; chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "execute" and .planned and .recon_pending == false'
setstate '.phase="plan" | .recon_pending=false | .planned=false'; chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "plan" and (.planned|not) and .recon_pending == false'
setstate '.phase="plan" | .recon_pending=false | .planned=false'; chk 0 subagent-stop "$(stop Plan '')"; assert '.phase == "execute" and .planned'
setstate '.phase="plan" | .recon_pending=true | .planned=false | .explored=true'
chk 0 subagent-stop "$(stop Explore '')"; assert '.phase == "plan" and (.planned|not) and .recon_pending == true'
chk 0 subagent-stop "$(jq -c '.agent_id="child"' <<<"$(stop Explore '')")"; assert '.phase == "plan" and (.planned|not)'
# B1: an Explore stop that changes phase clears recon_pending, so it cannot cross into plan or grade.
setstate '.phase="explore" | .recon_pending=true | .explored=false | .planned=false'
chk 0 subagent-stop "$(stop Explore '')"; assert '.phase == "plan" and .explored and .recon_pending == false'
chk 0 subagent-stop "$(stop general-purpose '')"; assert '.phase == "plan" and (.planned|not) and .recon_pending == false'
setstate '.phase="verify" | .recon_pending=true'
chk 0 subagent-stop "$(stop Explore '')"; assert '.phase == "grade" and .recon_pending == false'
start=$(date +%s%N); for i in {1..50}; do bash "$G" pretool <<<'{"session_id":"perf","tool_name":"Read"}' >/dev/null 2>&1; done; elapsed=$(( ($(date +%s%N)-start)/50/1000000 )); n=$((n+1)); [[ $elapsed -lt 50 ]] || { f=$((f+1)); echo "FAIL average ${elapsed}ms"; }
echo "cases=$n fail=$f pretool_avg=${elapsed}ms"
[[ $f -eq 0 ]]
