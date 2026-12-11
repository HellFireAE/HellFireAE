# Orchestration tooling

This repo carries the generic parts of a multi-agent coding workflow: a status table for `src/` submodules,
and a CalVer changelog generated from git. Everything here is company-neutral. Placeholders such as
`OWNER/REPO`, `example.com` and `PROJ-123` stand in for real values.

## Pieces

The Claude Code hook scripts come from HellFireAE/conductor-engine, not from this repo. They are
pinned per project through the `conductor/hooks` symlink. See `config/.claude/hooks/README.md` for
where they live and for the history reference.

| Path | What it is |
|------|------------|
| `conductor/hooks/agent-gate.sh` | Legacy PreToolUse gate for `Agent`/`Task`. Subagent calls are checked against the allowlist and a model ladder set by the session strike count. Main-thread calls are checked against the allowlist only, with no strike check. Phase routing is in `router.sh`, which the example does not wire. |
| `conductor/hooks/agent-gate-compas.sh` | Per-track PreToolUse gate. Same allowlist, but the grade comes from the child's own track entry. `COMPAS_LEGACY=1` selects the legacy behaviour. |
| `conductor/hooks/router.sh` | Session-level state router (phase, strikes, quarantine). Predecessor of `compas.sh`; it differs in the ways listed in [ADR 0011](adr/0011-two-tier-maintainer-student-teacher-routing.md). |
| `conductor/hooks/compas.sh` | Per-track state router (phase, strikes, learning notes). Hook entry points: `session-start`, `pretool`, `subagent-stop`. |
| `conductor/hooks/compas-validate.jq` | Shared jq validator for compas state, read by `compas.sh` and `agent-gate-compas.sh`. |
| `config/.claude/hooks/README.md` | Pointer to the hooks in conductor-engine, with the history reference. |
| `config/.claude/settings.example.json` | Hook wiring only, calling the hooks through `conductor/hooks`. Not a live settings file. |
| `scripts/changelog.sh` | Generates `CHANGELOG.md` from `git log --first-parent`, one CalVer section per day. See [ADR 0010](adr/0010-calver-changelog-generated-from-git.md). |
| `scripts/src-status.sh` | Table of the submodules under `src/`, with branch, ahead/behind, dirty state and open issue count. It writes nothing to the repos; the issue count calls `gh issue list` under `timeout(1)`. |
| `scripts/check-deny.sh` | Fails if a tracked text file contains a `DENY_STRINGS` term. Skips `workspace.conf` and `workspace.conf.example`. Run on demand (`make check-deny`); no hook or workflow runs it. |
| `scripts/lib/workspace-conf.sh` | Shared parser for `workspace.conf`. Sourced by the scripts above, never executed. |
| `.github/workflows/changelog.yml` | Runs `changelog.sh` on push to `main`. Commits and pushes `CHANGELOG.md` only when `git status --porcelain` reports it changed, including a new untracked file. |
| `docs/adr/0011-...` | Records the two-tier Maintainer / Student-Teacher routing that the hooks implement, where wired. |

## Wiring the hooks into `~/.claude/settings.json`

1. Copy the hooks block from `config/.claude/settings.example.json` into `~/.claude/settings.json`
   (merge with any existing `hooks` key; do not replace the whole file).
2. No path needs replacing. The example uses `$CLAUDE_PROJECT_DIR`, so the project root must contain the
   `conductor/hooks` symlink into the pinned conductor-engine copy.
3. The example wires only `agent-gate.sh`, on `Agent|Task`. Nothing else is wired. In particular, no
   Bash hook is wired, so the subagent push and remote guard in `router.sh` and `compas.sh` does not run
   from the example. To use the per-track gate instead, point the command at `agent-gate-compas.sh`.
   Set `COMPAS_LEGACY=1` (exactly `1`) to keep the legacy behaviour.
4. To enable the Bash guard or the state hooks, add the entries by hand. `router.sh` and `compas.sh`
   each take a hook event on stdin and dispatch on `pretool`, `subagent-stop` and `session-start`.
   Check each script's header for its exact entry point. This repo does not test that wiring.

Enforcement is best-effort and hook-level. The hooks run with the user's permissions, they are not a
sandbox, and the Bash guard lets through any command it cannot parse. Subagent calls get the guard only
where the hook is wired, as described above.

## Running the test suites

Run each suite with `TMPDIR=/dev/shm`. Every suite creates its scratch directories with `mktemp`
under `TMPDIR`: the four suites with an explicit `${TMPDIR:-...}` template, and the other suites
through plain `mktemp -d`, which GNU mktemp places under `TMPDIR` (checked: `TMPDIR=/dev/shm mktemp -d`
prints a path under `/dev/shm`). The suites use fake `gh` stubs where they touch it; they are not
designed to reach the network.

```sh
TMPDIR=/dev/shm bash scripts/changelog.test.sh
TMPDIR=/dev/shm bash scripts/src-status.test.sh
TMPDIR=/dev/shm bash scripts/workspace-conf.test.sh
```

The hook suites (`router`, `compas`, `agent-gate`) are no longer in this repo. They run from conductor-engine, with the hooks.

## Make targets

| Target | Effect |
|--------|--------|
| `make status` | Print the `src/` status table. It writes nothing to the repos and calls `gh issue list` for issue counts. |
| `make changelog` | Regenerate `CHANGELOG.md`. |
| `make changelog-check` | Non-zero if `CHANGELOG.md` is out of date. The script exits 1; Make reports exit 2 because the recipe failed. |
| `make check-deny` | Non-zero if a tracked text file contains a `DENY_STRINGS` term. The scan uses `git grep -I`, so binary files are skipped, and trims whitespace around each term. The script exits 1 on a hit and 2 if git grep fails; Make reports exit 2 for either. Exit 0 when the list is empty or nothing matches. |

## `workspace.conf`

Copy `workspace.conf.example` to `workspace.conf` at the repo root and edit it. `workspace.conf` is
tracked by design: it holds guardrail values (owner scope, deny terms, merge policy, timezone), not
secrets, and a fork edits it and commits it with the rest of the repo. Never put credentials, tokens,
personal identifiers you do not want public, or private hostnames in it. The file is parsed as plain
`KEY=VALUE`, one per line. It is parsed line by line and never sourced. Lines starting with `#` are
comments. Inline comments are not supported: text after `#` on a value line is part of the value.
`CHANGELOG_TZ=UTC # x` therefore exits 2 (not a zone), while `REQUIRED_REVIEWER_NOTE=Review # x` is
accepted with that text in it. A value may be wrapped in one pair of matching quotes.

Precedence for each key is: environment variable (when set, even if empty) > `workspace.conf` >
built-in default. Set `WORKSPACE_CONF=/other/path` to read a different file. An empty value uses the default path.

Unknown keys print a warning and are ignored. A line without `=`, or an invalid value from either the file
or the environment, exits with status 2 before the script does any work, so nothing is written.

| Variable | Default | Read by now | Meaning |
|----------|---------|-------------|---------|
| `WORKSPACE_OWNER` | empty | `src-status.sh` | When set, only GitHub remotes under this owner are queried for open issues (case-insensitive). Empty means no scope. Must be a GitHub owner name. |
| `HUMAN_MERGE_REMOTES` | empty (no hosts) | none yet | Comma-separated hosts where push and PR are allowed but merging stays manual. Host patterns may use `*`. |
| `AUTONOMOUS_MERGE_REMOTES` | none in code (`workspace.conf.example` sets `github.com`) | none yet | Comma-separated hosts where push, PR and merge may be automated. |
| `DENY_STRINGS` | empty | `check-deny.sh` | Comma-separated terms that must not appear in tracked text files. Matching is literal and case-insensitive, and each term is trimmed of surrounding whitespace. Binary files are skipped (`git grep -I`). Untracked files are not read. `workspace.conf` and `workspace.conf.example` are skipped. Empty disables the check. |
| `REQUIRED_REVIEWER_NOTE` | none in code (`workspace.conf.example` sets `Review before merge.`) | none yet | Plain text (at most 200 characters) for PR descriptions. |
| `CHANGELOG_TZ` | `America/New_York` | `changelog.sh` | IANA zone for CalVer day boundaries. Must name a non-empty file under `/usr/share/zoneinfo` that starts with the TZif magic bytes (no leading, trailing or doubled `/`, no `.`/`..`, no `posix/` or `right/`, at most 64 characters; a zone is accepted only if it names a regular file in the tree, so rule-based POSIX TZ strings with no file, such as `UTC0` or `EST5EDT,M3.2.0,M11.1.0`, are rejected). An invalid value, from the file or the environment, including an empty one, exits 2. If `/usr/share/zoneinfo` is missing the script exits 2 naming the missing database, even for the default zone; there is no fallback. The database path is fixed in `scripts/lib/workspace-conf.sh` and is not read from the environment; `TZDIR` is pinned to it for date conversion. |
| `DEFAULT_BRANCH` | `main` | none yet (parsed and validated) | Branch name the scripts treat as default. Validated, but no output depends on it yet. |

### Planned hook reads (not implemented)

The hooks do not read `workspace.conf` yet. A later step is planned to have them use:

- `AUTONOMOUS_MERGE_REMOTES` and `HUMAN_MERGE_REMOTES` to decide whether a merge may run automatically.
- `REQUIRED_REVIEWER_NOTE` for the text of PR descriptions.
- `DEFAULT_BRANCH` for branch checks.
- `DENY_STRINGS` as a commit-time guard, in addition to `make check-deny`.

Until then, changing these variables has no effect on hook behaviour.

## Addendum (2026-12-08): recon and Teacher plan-lock

- **Plan is retired.** `Agent(Plan)` is refused everywhere: from the main thread in any phase and at any model, and from subagents. `compas.sh`, `agent-gate-compas.sh`, the legacy `agent-gate.sh` and `router.sh` all drop it from their allow lists. `agent-gate.sh`, `agent-gate-compas.sh` and `compas.sh` print a retired message that names `Explore` and `feelings` as the replacement. `router.sh` prints only the generic `router: denied`. The reasoning is in conductor-engine ADR 0025 (proposed).
- **Recon is read-only.** Two agent types do recon, and both are read-only:
  - `Explore` (haiku) in phases explore, verify and done, as before.
  - `feelings` (a gut-check and recon agent run through agy). It is dispatched from the main thread only. The first prompt line must be `TRACK: <label>`, and the prompt must carry the READ-ONLY marker. `--write` and `--background` are denied. It is allowed in every non-quarantine phase (explore, plan, execute, verify, grade, done) and denied when the label is quarantined. The model argument is ignored. A child (subagent) `feelings` call is denied.
  - A feelings stop writes no state and is advisory. It does not satisfy the explore-to-plan or verify-to-grade transitions. Those still need their own stops.
  - The feelings charter (`.claude/agents/feelings.md`, line 43) says that when the agy CLI is unavailable the seat is played directly and the run is recorded as `cli: unavailable(reason)`. No gate reads that line. An unavailable run is a flag on the task, not an attempt, and does not move the strike ladder.
  - Writer-role feelings is not dispatchable under the gates. Writer work goes to `logic`.
- **Teacher (action) locks the plan.** In phase plan the Teacher may be dispatched read-only: the READ-ONLY marker is required, and `--write` and `--background` are denied.
  - `VERDICT: PASS` moves the entry to phase execute with `planned=true`.
  - `VERDICT: FAIL` leaves the entry in phase plan with strikes unchanged. A failed plan is not a strike.
  - No verdict leaves the state unchanged.
  - The Teacher returns the plan text, and the main thread records it as `plan.md`. The Teacher locks the plan; the main thread records it. This replaces the earlier wording that the Teacher writes the locked plan.
- **Legacy gate and router.** `agent-gate.sh` and `router.sh` got the same type rules: Plan removed, feelings allowed from the main thread and denied as a child, and action allowed in plan. They have no per-track state, so neither checks the TRACK line. `agent-gate.sh` checks no READ-ONLY marker either. `router.sh` does enforce READ-ONLY (and no `--write` or `--background`) for main-thread `feelings` and for the Teacher in phases plan and grade. The TRACK check applies in compas mode only.
