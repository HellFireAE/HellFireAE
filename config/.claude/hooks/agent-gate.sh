#!/usr/bin/env bash
# PreToolUse (matcher: Agent). Phase-agnostic allowlist: router.sh enforces phase and the
# Student model ladder. Teacher (Codex) is allowed only when its plugin is installed.
# Unknown plugin cache state fails closed; confirmed absence denies the Codex Teacher.
# Explore and Plan are main-thread recon only (ADR 0018): denied when the caller is a subagent.
# Subagent Agent/Task calls (Gap A, Phase 2): general-purpose|claude with model at or below the session grade
# (strikes from $ROUTER_STATE_DIR/<session_id>.json, read-only; missing = 0). Same case table as router.sh child_agent_gate.
child_deny() { echo "agent-gate: ${1:-denied}. Subagent Agent/Task calls are allowed only for general-purpose or claude with model haiku, sonnet or opus, at or below the session grade (strikes 0 = haiku, 1 = sonnet, 2+ = opus)." >&2; exit 2; }
child_gate() {
  local t m sid strikes rank want
  [[ $(jq -r '.tool_input|type' <<<"$payload") == object ]] || child_deny "child Agent call needs an object tool_input"
  t=$(jq -r 'if (.tool_input.subagent_type|type)=="string" then .tool_input.subagent_type else "" end' <<<"$payload")
  m=$(jq -r 'if (.tool_input.model|type)=="string" then .tool_input.model else "" end' <<<"$payload")
  sid=$(jq -r 'if (.session_id|type)=="string" then .session_id else "" end' <<<"$payload")
  case $t in
    general-purpose|claude) ;;
    *) child_deny "subagent type $t not allowed" ;;
  esac
  strikes=0
  if [[ $sid =~ ^[A-Za-z0-9_-]{1,128}$ && -f $state_dir/$sid.json ]]; then
    strikes=$(jq -er -s 'if length == 1 and (.[0]|type) == "object" and (.[0].strikes|type) == "number" and .[0].strikes >= 0 and (.[0].strikes|floor) == .[0].strikes then (if .[0].strikes > 2 then 2 else .[0].strikes end) else error("state") end' "$state_dir/$sid.json" 2>/dev/null) || child_deny "session state unreadable"
  fi
  rank=$((strikes > 2 ? 2 : strikes))
  case $m in haiku) want=0 ;; sonnet) want=1 ;; opus) want=2 ;; *) child_deny "subagent model must be haiku, sonnet or opus" ;; esac
  ((want <= rank)) || child_deny "subagent model above the session grade"
  return 0
}
deny() { echo "agent-gate: ${1:-denied}. Allowed: main thread Agent(Explore, haiku) and Agent(Plan, opus) for recon, or Agent(general-purpose, haiku) with READ-ONLY in the prompt as recon fallback (explore, verify, done), or Agent(general-purpose, opus) with READ-ONLY in the prompt as plan fallback (plan); Agent(codex:codex-rescue) as read-only Teacher; Agent(general-purpose|claude) with model haiku, sonnet or opus as Student. Subagents may not call Explore or Plan." >&2; exit 2; }
command -v jq >/dev/null || deny "jq missing"
state_dir=${ROUTER_STATE_DIR:-$HOME/.claude/state/router}
payload=$(cat) || deny "bad payload"
codex_installed() {
  if [[ -n ${CODEX_PLUGIN_DIR:-} ]]; then
    [[ -d $CODEX_PLUGIN_DIR ]]
  else
    local dir root=${AGENT_GATE_PLUGIN_ROOT:-$HOME/.claude/plugins/cache}
    [[ -d $root && -r $root && -x $root ]] || return 2
    for dir in "$root"/*/codex; do
      [[ -d $dir ]] && return 0
    done
    return 1
  fi
}
choice=$(jq -er -s '
  if length != 1 or (.[0] | type) != "object" then error("bad payload")
  elif (.[0].agent_id | type) == "string" and (.[0].agent_id | length) > 0 then
    (if (.[0].tool_input | type) == "object" and (.[0].tool_input.subagent_type | IN("Explore","Plan")) then "child_recon" else "child" end)
  elif (.[0].tool_input | type) != "object" then error("bad tool_input")
  else .[0].tool_input as $input |
    if $input.subagent_type == "Explore" or $input.subagent_type == "Plan" then "always"
    elif $input.subagent_type == "codex:codex-rescue" then "codex"
    elif ($input.subagent_type | IN("general-purpose","claude")) and ($input.model | IN("haiku","sonnet","opus")) then "always"
    else "deny" end
  end' <<<"$payload" 2>/dev/null) || deny "bad payload"
case $choice in
  always) exit 0 ;;
  child) child_gate; exit 0 ;;
  child_recon) deny "subagent may not call Explore or Plan" ;;
  codex) codex_installed && exit 0; deny "Codex plugin unavailable" ;;
  *) deny "agent type or model not allowed" ;;
esac
