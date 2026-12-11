# Two-tier Maintainer / Student-Teacher routing with per-track state

## Status
Accepted

Hook implementation moved to HellFireAE/conductor-engine under `hooks/` (#42).

## Context
An AI coding agent working through a multi-phase plan tends to do three things a reviewer would not accept: edit code from the coordinating session, declare a phase finished without independent checking, and retry the same failing step at the same capability level without escalating. Plan phases also need a way to be parked for a human when the agent keeps failing on them.

The routing rules are implemented as hooks, not only as instructions, because a prompt-level rule is easy for an agent to drift from during a long session.

## Decision
- **Maintainer (main thread).** The coordinating session is a state router and git/PR owner. When `compas.sh` or `router.sh` is wired as a PreToolUse hook, it denies Write, Edit and test runs from the main thread (best-effort; `settings.example.json` wires neither). Recon is dispatched from the main thread only, as the Explore and Plan bullet below describes. On the main thread, `router.sh` accepts `Plan` only in the plan phase.
- **Students (execution).** Work is executed by the `logic` agent (seat 2-logic) on a capability ladder: haiku, then sonnet, then opus, chosen by the number of recorded strikes on the phase. Each plan phase starts at the lowest rung. The Bash guards in `router.sh` and `compas.sh` deny pushes and remote mutation from subagents when wired. They are best-effort regex checks on the command text, and `settings.example.json` does not wire them.
- **Teacher gate.** The read-only `action` agent (seat 3-action) grades a phase after execution, or after the top rung. The default behaviour is `compas.sh`'s, per track: PASS marks the phase done and resets its strikes to 0, and a PASS does not choose the next phase (the Maintainer does). FAIL returns the phase to execute and adds a strike. The third counted FAIL sets strike 3. The label is quarantined by a valid main-thread dispatch that reaches it with at least three strikes; until a human resets it, it stays quarantined. A `learning` call reverses one strike for an open counted FAIL and is refused on a quarantined label, so a learning call before that dispatch prevents the quarantine. Subagent dispatches never quarantine. Routing phases and Teacher verdicts transition on subagent stops. The legacy `router.sh` differs in the table below.
- **Per-track state.** Phase and strikes are kept per plan label in `compas.sh`, which succeeds the earlier single-session `router.sh`. The per-track `recon_pending` flag is a vestigial schema field: nothing sets it true or reads it for routing. It is kept only because `compas-validate.jq` requires it; a follow-up may remove it. The gate (`agent-gate-compas.sh`) reads the child's own track entry. The legacy gate (`agent-gate.sh`) reads the session-level state. Recovery from quarantine is a `reset` run by a human from a shell outside Claude.
- **Explore and Plan.** Subagent calls to them are denied by both routers. The main thread may dispatch them by phase and model: Explore haiku in explore, verify or done (done restarts to explore), and Plan opus in plan.

The legacy `router.sh` (session-level state) shares the phase labels, PASS reset, the subagent Explore/Plan denial and the main-thread test-run and reset denials with `compas.sh`. These differ:

| Behaviour | `compas.sh` (default) | `router.sh` (legacy) |
|---|---|---|
| Third counted FAIL | strike 3 at the stop; quarantined by the next valid main-thread dispatch that finds strike 3 (a `learning` call first prevents it) | quarantined at the stop |
| `learning` | yes; refused on a quarantined label | no such command |
| Quarantine marker | `quarantine/<label>.json` | `quarantine/<sha256 of repo root>.json` |
| Reset | per track, or all labels | session state and the cwd repo's marker |

Each script's header is the reference for anything not listed here.

## Considered Options
- **One agent does everything** (rejected: no independent grading, and the agent that wrote the change would also judge it).
- **Advisory rules in a prompt only** (rejected: a long session drifts from prompt-only rules; hooks can deny the call).
- **Always use the most capable model** (rejected: costly for routine phases, and it hides the signal that a phase needs escalation).
- **Human review of every phase** (rejected: the human becomes the bottleneck; the human is involved at quarantine and at plan approval instead).

## Consequences
- Agent and Task calls pass through a gate hook only when one is wired. `settings.example.json` wires `agent-gate.sh`. The table test `agent-gate.test.sh` runs against `agent-gate-compas.sh` by default. Its legacy group runs for either gate, and `--legacy-only` runs only that group.
- The Teacher is the `action` agent, which runs the Codex CLI when available and otherwise plays the seat directly as Claude.
- Changing a rule means changing the hook and its tests together, and the change should be recorded in a new ADR rather than by editing this one.
- Hooks guard against mistakes, not against a determined agent. Subagents run with the user's permissions, so the gates are not a sandbox. Enforcement is best-effort and hook-level.

## Addendum (2026-12-08)
- `general-purpose` and `claude` subagent types are disallowed as Students; only `logic` is allowed, with no alias. The Teacher type is `action` (formerly `codex:codex-rescue`).
- The READ-ONLY recon fallback (and its `recon_pending` state) was dropped from `router.sh`, `compas.sh` and `agent-gate.sh`. Explore (haiku) and Plan (opus) remain the recon path.

## Addendum (2026-12-08): recon and Teacher plan-lock
This addendum supersedes the Explore and Plan bullet in Decision and the Plan clause of the earlier addendum above. The earlier text stays as written.
- **Plan is retired.** `Agent(Plan)` is refused by every gate and router, from the main thread and from subagents, in any phase and at any model. Recon is `Explore` (haiku) and `feelings`, both read-only. The reasoning is in conductor-engine ADR 0025 (proposed).
- **feelings is advisory recon.** It is dispatched from the main thread only, with a `TRACK: <label>` first line and the READ-ONLY marker, and it is allowed in every non-quarantine phase. It writes no state and does not satisfy the explore-to-plan or verify-to-grade transitions. The feelings charter (`.claude/agents/feelings.md`, line 43) records an unavailable CLI as `cli: unavailable(reason)`; no gate reads it. An unavailable run is a flag on the task, not an attempt. Writer-role feelings is not dispatchable under the gates; writer work goes to `logic`.
- **Teacher plan-lock.** The Teacher (`action`) may be dispatched read-only in phase plan to lock the plan. `VERDICT: PASS` moves the entry to execute with `planned=true`. `VERDICT: FAIL` leaves it in plan with strikes unchanged. The Teacher returns the plan text and the main thread records `plan.md`: the Teacher locks it, the main thread records it.
- **Legacy gate and router.** `agent-gate.sh` and `router.sh` got the same type rules. Neither checks the TRACK line, since they have no per-track state. `agent-gate.sh` checks no READ-ONLY marker; `router.sh` still enforces READ-ONLY for main-thread `feelings` and for the Teacher in plan and grade.
