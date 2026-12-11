# Claude Code hooks: moved to conductor-engine

The hook scripts that used to live in this directory are no longer kept here. They now live in
HellFireAE/conductor-engine under `hooks/`: `agent-gate.sh`, `agent-gate-compas.sh`, `router.sh`,
`compas.sh`, `compas-validate.jq`, and their test suites.

Each project pins the engine copy it uses. The `conductor/hooks` symlink points into that pinned
copy. Settings call a hook as `bash "$CLAUDE_PROJECT_DIR"/conductor/hooks/<file> <event>`, and
`config/.claude/settings.example.json` shows the wiring.

History reference: the last commit of this repo that carried these files is
d613a3dff2d7e5ff2fa9dd4b4c1d7712e59234c9. Read the old copies with `git show` on that commit.
