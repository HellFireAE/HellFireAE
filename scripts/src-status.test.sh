#!/usr/bin/env bash
# Tests for scripts/src-status.sh. Builds an offline fixture under
# ${TMPDIR:-/dev/shm}: local-path remotes, a workspace repo with submodules
# under src/ (one dirty, one nested, one uninitialised, one non-GitHub remote)
# and a fake gh on PATH. No network, no real gh.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
SCRIPT="$HERE/src-status.sh"

cases=0
fail=0
pass() { cases=$((cases + 1)); }
bad() { cases=$((cases + 1)); fail=$((fail + 1)); echo "FAIL: $1" >&2; }
expect_eq() { if [ "$2" = "$3" ]; then pass; else bad "$1 (got: $2, want: $3)"; fi; }
expect_contains() { case "$2" in *"$3"*) pass ;; *) bad "$1 (missing: $3)" ;; esac; }
expect_not_contains() { case "$2" in *"$3"*) bad "$1 (unexpected: $3)" ;; *) pass ;; esac; }

ROOT="$(mktemp -d "${TMPDIR:-/dev/shm}/src-status-test.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
G=(git -c protocol.file.allow=always -c commit.gpgSign=false -c tag.gpgSign=false)

mkrepo() {
  mkdir -p "$1"
  "${G[@]}" -C "$1" init -q -b main
  echo base > "$1/f.txt"
  "${G[@]}" -C "$1" add -A
  "${G[@]}" -C "$1" commit -q -m init
}

# ── Fixture ──────────────────────────────────────────────────────────────────
REM="$ROOT/remotes"
mkrepo "$REM/gamma"
mkrepo "$REM/beta"
"${G[@]}" -C "$REM/beta" submodule add -q "$REM/gamma" deps/gamma
"${G[@]}" -C "$REM/beta" commit -q -m "add gamma"
mkrepo "$REM/alpha"

WS="$ROOT/ws"
mkrepo "$WS"
"${G[@]}" -C "$WS" submodule add -q "$REM/alpha" src/alpha
"${G[@]}" -C "$WS" submodule add -q "$REM/beta" src/beta

# 12-level chain: deep0 -> n -> n ... -> deep11, mounted at src/deep.
prev="$REM/deep11"
mkrepo "$prev"
for i in 10 9 8 7 6 5 4 3 2 1 0; do
  mkrepo "$REM/deep$i"
  "${G[@]}" -C "$REM/deep$i" submodule add -q "$prev" n
  "${G[@]}" -C "$REM/deep$i" commit -q -m "add n"
  prev="$REM/deep$i"
done
"${G[@]}" -C "$WS" submodule add -q "$REM/deep0" src/deep

"${G[@]}" -C "$WS" submodule update -q --init --recursive

# Declared remotes: alpha is GitHub, beta is a non-GitHub host (ssh host form).
git config -f "$WS/.gitmodules" submodule.src/alpha.url git@github.com:fixture-owner/alpha.git
git config -f "$WS/.gitmodules" submodule.src/beta.url git@git.example.net:fixtureorg/fixtureproj/beta
# delta is declared but never checked out.
git config -f "$WS/.gitmodules" submodule.src/delta.path src/delta
git config -f "$WS/.gitmodules" submodule.src/delta.url git@github.com:fixture-owner/delta.git
"${G[@]}" -C "$WS" add .gitmodules
"${G[@]}" -C "$WS" commit -q -m "wire submodules"

# alpha: tracks origin/main, one local commit ahead, and a dirty worktree.
A="$WS/src/alpha"
"${G[@]}" -C "$A" checkout -q -B main origin/main
"${G[@]}" -C "$A" branch -q --set-upstream-to=origin/main main
echo local >> "$A/f.txt"
"${G[@]}" -C "$A" commit -q -am "local change"
echo dirty >> "$A/f.txt"

# beta: branch with no upstream, clean. gamma (nested) stays detached and clean.
"${G[@]}" -C "$WS/src/beta" checkout -q -B main
"${G[@]}" -C "$WS/src/beta" branch -q --unset-upstream main

# Fake gh: answers only for fixture-owner/alpha; can be forced to fail.
FAKEBIN="$ROOT/fakebin"
mkdir -p "$FAKEBIN"
export GH_FAKE_LOG="$ROOT/gh.log"
cat > "$FAKEBIN/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$GH_FAKE_LOG"
if [ "${GH_FAKE_SLEEP:-0}" = 1 ]; then exec -a "${GH_FAKE_MARK:-gh-marker}" sleep 30; fi
if [ "${GH_FAKE_TRAP:-0}" = 1 ]; then trap '' TERM; while :; do sleep 1; done; fi
if [ "${GH_FAKE_FAIL:-0}" = 1 ]; then echo "gh: boom" >&2; exit 1; fi
case "$*" in
  *"--repo fixture-owner/alpha "*) echo 3 ;;
  *) echo "gh: could not resolve repository" >&2; exit 1 ;;
esac
EOF
chmod +x "$FAKEBIN/gh"

# ── Structure and syntax ─────────────────────────────────────────────────────
bash -n "$SCRIPT" 2>/dev/null; expect_eq "script passes bash -n" "$?" 0
test -x "$SCRIPT"; expect_eq "script is executable" "$?" 0

# ── Table with gh disabled ───────────────────────────────────────────────────
out="$(SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$WS" 2>&1)"; rc=$?
expect_eq "exit code 0 with explicit WORKSPACE_ROOT" "$rc" 0
expect_contains "header row" "$out" "| Path | Remote | Branch | Ahead/Behind | Dirty | Open issues |"

row() { printf '%s\n' "$out" | grep -F "| $1 |" | head -n 1; }

alpha_row="$(row src/alpha)"
expect_contains "alpha row present" "$alpha_row" "| src/alpha |"
expect_contains "alpha remote is owner/repo" "$alpha_row" "| fixture-owner/alpha |"
expect_contains "alpha branch" "$alpha_row" "| main |"
expect_contains "alpha ahead/behind vs upstream" "$alpha_row" "| +1/-0 |"
expect_contains "alpha dirty flag" "$alpha_row" "| yes |"
expect_contains "gh disabled gives n/a" "$alpha_row" "| n/a |"

beta_row="$(row src/beta)"
expect_contains "beta row present" "$beta_row" "| src/beta |"
expect_contains "non-GitHub remote uses host form" "$beta_row" "| git.example.net:fixtureorg/fixtureproj/beta |"
expect_contains "non-GitHub remote has no issue count" "$beta_row" "| n/a (no upstream) | no | n/a |"

nested_row="$(row src/beta/deps/gamma)"
expect_contains "nested submodule row present" "$nested_row" "| src/beta/deps/gamma |"
expect_contains "nested submodule detached" "$nested_row" "| (detached) | n/a (detached) | no | n/a |"
expect_eq "nested submodule listed exactly once" \
  "$(printf '%s\n' "$out" | grep -cF "| src/beta/deps/gamma |")" 1

deep_path="src/deep"
for _ in $(seq 11); do deep_path="$deep_path/n"; done
expect_contains "12-level nested submodule row present (no depth cap)" "$out" "| $deep_path |"

delta_row="$(row src/delta)"
expect_contains "uninitialised row present" "$delta_row" "| src/delta |"
expect_contains "uninitialised shows not checked out" "$delta_row" "| (not checked out) |"
expect_contains "uninitialised keeps declared remote" "$delta_row" "| fixture-owner/delta |"

# ── Default WORKSPACE_ROOT: git toplevel of cwd ──────────────────────────────
out_default="$(cd "$WS" && SRC_STATUS_NO_GH=1 bash "$SCRIPT" 2>&1)"; rc=$?
expect_eq "default root exit code 0" "$rc" 0
expect_contains "default root finds alpha" "$out_default" "| src/alpha |"

# ── gh integration (fake gh on PATH) ─────────────────────────────────────────
: > "$GH_FAKE_LOG"
out_gh="$(env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" 2>&1)"; rc=$?
expect_eq "gh success exit code 0" "$rc" 0
expect_contains "gh count shown for GitHub remote" "$out_gh" "| +1/-0 | yes | 3 |"
expect_not_contains "gh never queried for non-GitHub remote" "$(<"$GH_FAKE_LOG")" "fixtureproj"
expect_contains "non-GitHub remote stays n/a with gh present" "$out_gh" "| n/a (no upstream) | no | n/a |"

out_fail="$(env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" GH_FAKE_FAIL=1 bash "$SCRIPT" "$WS" 2>&1)"; rc=$?
expect_eq "gh failure does not fail the script" "$rc" 0
expect_contains "gh failure shows n/a" "$out_fail" "| +1/-0 | yes | n/a |"

# ── Read-only: status must not rewrite the submodule index ───────────────────
GAMMA="$WS/src/beta/deps/gamma"
GAMMA_IDX="$(git -C "$GAMMA" rev-parse --absolute-git-dir)/index"
OLD_EPOCH=946684800
touch -d "@$OLD_EPOCH" "$GAMMA_IDX"
# Stale stat info: a status without --no-optional-locks would refresh and rewrite the index.
touch "$GAMMA/f.txt"
SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$WS" >/dev/null 2>&1
expect_eq "status leaves submodule index mtime unchanged" \
  "$(stat -c %Y "$GAMMA_IDX")" "$OLD_EPOCH"

# ── gh: counts must not be capped at the default page size ───────────────────
: > "$GH_FAKE_LOG"
env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" >/dev/null 2>&1
expect_contains "gh queried with --limit 1000" "$(<"$GH_FAKE_LOG")" "--limit 1000"

# ── SRC_STATUS_NO_GH=1 never invokes gh ─────────────────────────────────────
rm -f "$GH_FAKE_LOG"
out_nogh="$(env SRC_STATUS_NO_GH=1 PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" 2>&1)"; rc=$?
expect_eq "NO_GH run exit code 0" "$rc" 0
expect_eq "NO_GH run never invokes gh" "$([ -e "$GH_FAKE_LOG" ] && echo invoked || echo none)" none

# ── gh timeout fallback when timeout(1) is absent ───────────────────────────
NOTIMEOUT="$ROOT/notimeout"
mkdir -p "$NOTIMEOUT"
for d in /usr/bin /bin; do
  for f in "$d"/*; do
    n="${f##*/}"
    [ "$n" = timeout ] && continue
    [ -e "$NOTIMEOUT/$n" ] || ln -s "$f" "$NOTIMEOUT/$n"
  done
done
PATH="$NOTIMEOUT" command -v timeout >/dev/null 2>&1; expect_eq "fallback PATH lacks timeout" "$?" 1
MARK="srcstatus-marker-$$"
export GH_FAKE_MARK="$MARK"
rm -f "$GH_FAKE_LOG"
before="$(pgrep -fc "$MARK" || true)"
out_to="$(env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$NOTIMEOUT" GH_FAKE_SLEEP=1 SRC_STATUS_GH_TIMEOUT=1 bash "$SCRIPT" "$WS" 2>&1)"; rc=$?
expect_eq "no timeout(1): exit 0" "$rc" 0
expect_eq "no timeout(1): gh never invoked" "$([ -e "$GH_FAKE_LOG" ] && echo invoked || echo none)" none
expect_contains "no timeout(1): shows n/a" "$out_to" "| +1/-0 | yes | n/a |"
expect_eq "no timeout(1): no stray children" "$(pgrep -fc "$MARK" || true)" "$before"

# With timeout(1): a gh that sleeps is killed at the bound, leaves no children.
start="$(date +%s)"
out_k="$(env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" GH_FAKE_SLEEP=1 SRC_STATUS_GH_TIMEOUT=1 bash "$SCRIPT" "$WS" 2>&1)"; rc=$?
elapsed=$(( $(date +%s) - start ))
expect_eq "timeout(1) kill: exit 0" "$rc" 0
expect_eq "timeout(1) kill: bounded" "$([ "$elapsed" -lt 10 ] && echo ok || echo slow)" ok
expect_contains "timeout(1) kill: shows n/a" "$out_k" "| +1/-0 | yes | n/a |"
expect_eq "timeout(1) kill: no stray children" "$(pgrep -fc "$MARK" || true)" "$before"

# With timeout(1): a gh that traps and ignores TERM is still killed (-k) and bounded.
start="$(date +%s)"
out_trap="$(env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" GH_FAKE_TRAP=1 SRC_STATUS_GH_TIMEOUT=1 bash "$SCRIPT" "$WS" 2>&1)"; rc=$?
elapsed=$(( $(date +%s) - start ))
expect_eq "TERM-ignoring gh: exit 0" "$rc" 0
expect_eq "TERM-ignoring gh: returns under 10s" "$([ "$elapsed" -lt 10 ] && echo ok || echo slow)" ok
expect_contains "TERM-ignoring gh: shows n/a" "$out_trap" "| +1/-0 | yes | n/a |"

# ── Symlink cycle inside src/ terminates (resolved-path guard) ──────────────
# gamma/up -> ../.. resolves to ws/src/beta, which is already being walked.
mkdir -p "$GAMMA"
git config -f "$GAMMA/.gitmodules" submodule.up.path up
git config -f "$GAMMA/.gitmodules" submodule.up.url git@github.com:fixture-owner/up.git
ln -s ../.. "$GAMMA/up"
out_cyc="$(SRC_STATUS_NO_GH=1 timeout 20 bash "$SCRIPT" "$WS" 2>/dev/null)"; rc=$?
expect_eq "symlink cycle terminates with exit 0" "$rc" 0
expect_eq "symlink cycle row emitted once" \
  "$(printf '%s\n' "$out_cyc" | grep -cF "| src/beta/deps/gamma/up |")" 1
# Exact fixture rows: alpha, beta, gamma, gamma/up, deep0..deep11 (12), delta = 17.
expect_eq "cycle fixture emits exactly 17 src rows" \
  "$(printf '%s\n' "$out_cyc" | grep -c '^| src/')" 17
expect_eq "cycle is not walked through the symlink" \
  "$(printf '%s\n' "$out_cyc" | grep -c 'gamma/up/')" 0

# ── Raw .gitmodules path validation (root and nested) and symlink escape ────
git config -f "$WS/.gitmodules" submodule.bad1.path ./src/evilx
git config -f "$WS/.gitmodules" submodule.bad1.url git@github.com:fixture-owner/evilx.git
git config -f "$WS/.gitmodules" submodule.bad2.path src/./evily
git config -f "$WS/.gitmodules" submodule.bad2.url git@github.com:fixture-owner/evily.git
git config -f "$WS/.gitmodules" submodule.bad3.path /abs/evilz
git config -f "$WS/.gitmodules" submodule.bad3.url git@github.com:fixture-owner/evilz.git
git config -f "$WS/.gitmodules" submodule.bad4.path src/evilt/
git config -f "$WS/.gitmodules" submodule.bad4.url git@github.com:fixture-owner/evilt.git
git config -f "$WS/.gitmodules" submodule.bad5.path src/evilsym
git config -f "$WS/.gitmodules" submodule.bad5.url git@github.com:fixture-owner/evilsym.git
mkrepo "$ROOT/external"
ln -s "$ROOT/external" "$WS/src/evilsym"
git config -f "$WS/src/beta/.gitmodules" submodule.nbad1.path /abs/evilw
git config -f "$WS/src/beta/.gitmodules" submodule.nbad1.url git@github.com:fixture-owner/evilw.git
git config -f "$WS/src/beta/.gitmodules" submodule.nbad2.path ../evilv
git config -f "$WS/src/beta/.gitmodules" submodule.nbad2.url git@github.com:fixture-owner/evilv.git
out_p="$(SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$WS" 2>/dev/null)"; rc=$?
expect_eq "unsafe raw paths: exit 0" "$rc" 0
for needle in evilx evily evilz evilt evilsym evilw evilv; do
  expect_not_contains "unsafe path emits no row: $needle" "$out_p" "$needle"
done
expect_contains "valid rows survive unsafe entries" "$out_p" "| src/alpha |"

# ── Unsafe .gitmodules path (src/../outside) is never emitted ───────────────
git config -f "$WS/.gitmodules" submodule.src/../outside.path src/../outside
git config -f "$WS/.gitmodules" submodule.src/../outside.url git@github.com:fixture-owner/outside.git
mkrepo "$WS/outside"
out_tr="$(SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$WS" 2>/dev/null)"; rc=$?
expect_eq "traversal path exits 0" "$rc" 0
expect_not_contains "traversal path emits no row" "$out_tr" "outside"

# ── Adversarial sweep: fresh workspace W2 ────────────────────────────────────
W2="$ROOT/w2"
mkrepo "$W2"
mkdir -p "$W2/src"
gm2="$W2/.gitmodules"
decl() { # decl NAME PATH [URL]
  git config -f "$gm2" "submodule.$1.path" "$2"
  if [ "$#" -ge 3 ]; then git config -f "$gm2" "submodule.$1.url" "$3"; fi
}
# newline / CR / tab inside a path: no false `src/new` row.
git config -f "$gm2" "submodule.nl.path" $'src/new\n../bad'
git config -f "$gm2" "submodule.nl.url" git@github.com:o/nl.git
git config -f "$gm2" "submodule.cr.path" $'src/crx\r'
git config -f "$gm2" "submodule.tab.path" $'src/tabx\ty'
mkdir -p "$W2/src/new"
# missing leaf under an escaping symlink; the symlink itself; dangling symlinks.
mkdir -p "$ROOT/outside_dir"
ln -s "$ROOT/outside_dir" "$W2/src/escape"
decl esc src/escape/missing git@github.com:o/esc.git
decl esc2 src/escape git@github.com:o/esc2.git
ln -s "$ROOT/nowhere" "$W2/src/dangle_out"
decl dout src/dangle_out git@github.com:o/dout.git
ln -s missing_target "$W2/src/dangle_in"
decl din src/dangle_in git@github.com:o/din.git
# regular file at a declared path; unreadable dir; broken .git; plain dir.
echo hi > "$W2/src/afile"
decl file src/afile git@github.com:o/file.git
mkdir -p "$W2/src/noperm/.git"; chmod 000 "$W2/src/noperm"
decl noperm src/noperm git@github.com:o/noperm.git
mkdir -p "$W2/src/broken"; echo "gitdir: /nonexistent/zzz" > "$W2/src/broken/.git"
decl broken src/broken git@github.com:o/broken.git
mkdir -p "$W2/src/plain"
decl plain src/plain git@github.com:o/plain.git
# junk .git file inside the W2 repo: must not be answered by the parent repo.
mkdir -p "$W2/src/ascend"; : > "$W2/src/ascend/.git"
decl ascend src/ascend git@github.com:o/ascend.git
# names differing from paths, URL shapes.
mkrepo "$W2/src/named"; decl "weird.name" src/named https://github.com/o/named.git
mkrepo "$W2/src/u1"; decl u1 src/u1 https://github.com/o/u1
mkrepo "$W2/src/u2"; decl u2 src/u2 ssh://git@github.com/o/u2.git
mkrepo "$W2/src/u3"; decl u3 src/u3 git@github.com:o/u3
mkrepo "$W2/src/u4"; decl u4 src/u4 "https://github.com/o/has space.git"
mkrepo "$W2/src/u5"; decl u5 src/u5 $'https://github.com/o/ctl\x01x.git'
mkrepo "$W2/src/u6"; decl u6 src/u6 ""
mkrepo "$W2/src/u7"; decl u7 src/u7
mkrepo "$W2/src/u8"; decl u8 src/u8 https://github.com/-bad/x
# same path declared twice under two names.
decl dupa src/u1 https://github.com/o/u1
decl dupb src/u1 https://github.com/o/u1
mkdir -p "$W2/src/unborn"; "${G[@]}" -C "$W2/src/unborn" init -q -b main
decl unborn src/unborn https://example.com/o/unborn.git
mkrepo "$W2/src/det"; "${G[@]}" -C "$W2/src/det" checkout -q --detach
decl det src/det https://example.com/o/det.git
mkrepo "$W2/src/nested"; decl nested src/nested https://example.com/o/nested.git
# last-declared sentinel proves the table was never aborted.
mkrepo "$W2/src/zlast"
decl zlast src/zlast git@github.com:o/zlast.git

out2="$(SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W2" 2>"$ROOT/w2.err")"; rc=$?
chmod 755 "$W2/src/noperm"
err2="$(<"$ROOT/w2.err")"
row2() { printf '%s\n' "$out2" | grep -F "| $1 |" | head -n 1; }
expect_eq "sweep: exit 0 despite hostile entries" "$rc" 0
expect_contains "sweep: table continues to last row" "$out2" "| src/zlast |"
expect_not_contains "newline path: no false src/new row" "$out2" "| src/new |"
expect_not_contains "newline path: no ../bad row" "$out2" "../bad"
expect_not_contains "CR path: no row" "$out2" "crx"
expect_not_contains "tab path: no row" "$out2" "tabx"
expect_contains "newline path: warning on stderr" "$err2" "unsafe submodule path"
expect_not_contains "escape/missing: no row" "$out2" "src/escape"
expect_not_contains "dangling symlink outside: no row" "$out2" "dangle_out"
expect_contains "dangling symlink inside: not checked out" "$(row2 'src/dangle\_in')" "| (not checked out) |"
expect_contains "regular file at path: not checked out" "$(row2 src/afile)" "| (not checked out) |"
expect_contains "unreadable dir: row present" "$(row2 src/noperm)" "| src/noperm |"
expect_contains "broken .git: (error) row" "$(row2 src/broken)" "| (error) |"
expect_contains "junk .git must not ascend to parent: (error)" "$(row2 src/ascend)" "| (error) |"
expect_contains "plain dir: not checked out" "$(row2 src/plain)" "| (not checked out) |"
expect_contains "name != path resolved to url" "$(row2 src/named)" "| o/named |"
expect_contains "url without .git" "$(row2 src/u1)" "| o/u1 |"
expect_contains "ssh:// url" "$(row2 src/u2)" "| o/u2 |"
expect_contains "scp url without .git" "$(row2 src/u3)" "| o/u3 |"
expect_contains "url with space is invalid" "$(row2 src/u4)" "| (invalid url) |"
expect_contains "url with control char is invalid" "$(row2 src/u5)" "| (invalid url) |"
expect_contains "empty url shows dash" "$(row2 src/u6)" "| - |"
expect_contains "missing url key shows dash" "$(row2 src/u7)" "| - |"
expect_eq "duplicate declaration: one row" "$(printf '%s\n' "$out2" | grep -cF '| src/u1 |')" 1
expect_contains "unborn branch row" "$(row2 src/unborn)" "| main | n/a (no upstream) | no |"
expect_contains "detached HEAD row" "$(row2 src/det)" "| (detached) | n/a (detached) |"
expect_contains "checkout without .gitmodules ok" "$(row2 src/nested)" "| main |"

# invalid owner names / spaced URLs never reach gh
: > "$GH_FAKE_LOG"
env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$W2" >/dev/null 2>&1
expect_not_contains "gh never sees invalid repo names" "$(<"$GH_FAKE_LOG")" "-bad"
expect_not_contains "gh never sees spaced url" "$(<"$GH_FAKE_LOG")" "space"

# gh count of exactly 1000 is shown as 1000+ (never a silent cap)
mv "$FAKEBIN/gh" "$FAKEBIN/gh.real"
printf '#!/usr/bin/env bash\necho 1000\n' > "$FAKEBIN/gh"; chmod +x "$FAKEBIN/gh"
out_k1="$(env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" 2>&1)"
expect_contains "gh count of 1000 shown as 1000+" "$out_k1" "| 1000+ |"
printf '#!/usr/bin/env bash\necho 999\n' > "$FAKEBIN/gh"
out_k2="$(env -u SRC_STATUS_NO_GH PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" 2>&1)"
expect_contains "gh count of 999 shown as-is" "$out_k2" "| 999 |"
mv "$FAKEBIN/gh.real" "$FAKEBIN/gh"

# hostile entries inside a checked-out submodule's own .gitmodules
git config -f "$W2/src/nested/.gitmodules" submodule.x.path $'inner\n../../bad'
git config -f "$W2/src/nested/.gitmodules" submodule.y.path escape2
ln -s "$ROOT/outside_dir" "$W2/src/nested/escape2"
out_n="$(SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W2" 2>/dev/null)"; rc=$?
expect_eq "nested hostile: exit 0" "$rc" 0
expect_not_contains "nested hostile: no nested rows" "$out_n" "src/nested/"

# ── Round 3: option-injection roots, malformed .gitmodules, markdown escaping ─
mkdir -p "$ROOT/cwd3"
mkrepo "$ROOT/cwd3/-dash"
mkdir -p "$ROOT/cwd3/-dash/src"
mkrepo "$ROOT/cwd3/-dash/src/dsub"
git config -f "$ROOT/cwd3/-dash/.gitmodules" submodule.dsub.path src/dsub
git config -f "$ROOT/cwd3/-dash/.gitmodules" submodule.dsub.url https://example.com/o/dsub.git
out_d="$(cd "$ROOT/cwd3" && SRC_STATUS_NO_GH=1 bash "$SCRIPT" -dash 2>&1)"; rc=$?
expect_eq "root starting with dash: exit 0" "$rc" 0
expect_contains "root starting with dash: row emitted" "$out_d" "| src/dsub |"
out_d2="$(cd "$ROOT/cwd3" && SRC_STATUS_NO_GH=1 bash "$SCRIPT" -nonexistent-dir 2>&1)"; rc=$?
expect_eq "dash-leading missing root: exit 2" "$rc" 2

# malformed .gitmodules warns (names the file) but still exits 0; empty/missing do not warn
W3="$ROOT/w3"
mkrepo "$W3"; mkdir -p "$W3/src"
printf '[submodule "x"\n\tpath = src/x\n' > "$W3/.gitmodules"
out_m="$(SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W3" 2>"$ROOT/w3.err")"; rc=$?
expect_eq "malformed .gitmodules: exit 0" "$rc" 0
expect_contains "malformed .gitmodules: warning names file" "$(<"$ROOT/w3.err")" "$W3/.gitmodules"
expect_contains "malformed .gitmodules: header still printed" "$out_m" "| Path |"
: > "$W3/.gitmodules"
SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W3" >/dev/null 2>"$ROOT/w3.err"
expect_eq "empty .gitmodules: no warning" "$(<"$ROOT/w3.err")" ""
rm -f "$W3/.gitmodules"
SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W3" >/dev/null 2>"$ROOT/w3.err"
expect_eq "missing .gitmodules: no warning" "$(<"$ROOT/w3.err")" ""
# valid file with no submodule entries: no warning
printf '[core]\n\tx = 1\n' > "$W3/.gitmodules"
SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W3" >/dev/null 2>"$ROOT/w3.err"
expect_eq "no-entry .gitmodules: no warning" "$(<"$ROOT/w3.err")" ""
# malformed nested .gitmodules also warns
mkrepo "$W3/src/nm"
git config -f "$W3/.gitmodules" submodule.nm.path src/nm
printf '[submodule "q"\n' > "$W3/src/nm/.gitmodules"
SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W3" >/dev/null 2>"$ROOT/w3.err"; rc=$?
expect_eq "nested malformed: exit 0" "$rc" 0
expect_contains "nested malformed: warning names nested file" "$(<"$ROOT/w3.err")" "src/nm/.gitmodules"

# markdown escaping: backslash first, then | * _ ` < > [ ]
W4="$ROOT/w4"
mkrepo "$W4"; mkdir -p "$W4/src"
mkrepo "$W4/src"'/a\*b'
git config -f "$W4/.gitmodules" submodule.m1.path 'src/a\*b'
git config -f "$W4/.gitmodules" submodule.m1.url 'https://example.com/o/a_b*c`d<e>f[g]h|i\j'
mkrepo "$W4/src/br"
"${G[@]}" -C "$W4/src/br" checkout -q -b 'we_ird<br>'
git config -f "$W4/.gitmodules" submodule.m2.path src/br
git config -f "$W4/.gitmodules" submodule.m2.url https://example.com/o/br.git
out_e="$(SRC_STATUS_NO_GH=1 bash "$SCRIPT" "$W4" 2>&1)"; rc=$?
expect_eq "escaping fixture: exit 0" "$rc" 0
expect_contains "path backslash and star escaped" "$out_e" '| src/a\\\*b |'
expect_contains "remote punctuation escaped" "$out_e" 'example.com:o/a\_b\*c\`d\<e\>f\[g\]h\|i\\j'
expect_contains "branch punctuation escaped" "$out_e" '| we\_ird\<br\> |'

# ── Round 4: env var value validation ────────────────────────────────────────
# A logging timeout(1) wrapper records the bound the script passes; gh is instant.
TOBIN="$ROOT/tobin"; mkdir -p "$TOBIN"
REAL_TIMEOUT="$(command -v timeout)"
printf '#!/usr/bin/env bash\necho "$*" >> "$TO_LOG"\nexec %s "$@"\n' "$REAL_TIMEOUT" > "$TOBIN/timeout"
chmod +x "$TOBIN/timeout"
export TO_LOG="$ROOT/to.log"
for v in 0 00 000 0.0 +0 0s "" -1 abc 1e3 " 5" "5 " 5s 1.5; do
  : > "$TO_LOG"
  err_t="$(env -u SRC_STATUS_NO_GH PATH="$TOBIN:$FAKEBIN:$PATH" SRC_STATUS_GH_TIMEOUT="$v" bash "$SCRIPT" "$WS" 2>&1 >/dev/null)"; rc=$?
  expect_eq "GH_TIMEOUT='$v': exit 0" "$rc" 0
  expect_contains "GH_TIMEOUT='$v': falls back to 30" "$(<"$TO_LOG")" "-k 2 30 "
  expect_contains "GH_TIMEOUT='$v': warns" "$err_t" "SRC_STATUS_GH_TIMEOUT"
done
# unset: default 30, no warning
: > "$TO_LOG"
err_t="$(env -u SRC_STATUS_NO_GH -u SRC_STATUS_GH_TIMEOUT PATH="$TOBIN:$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" 2>&1 >/dev/null)"
expect_contains "GH_TIMEOUT unset: default 30" "$(<"$TO_LOG")" "-k 2 30 "
expect_not_contains "GH_TIMEOUT unset: no warning" "$err_t" "SRC_STATUS_GH_TIMEOUT"
# valid values pass through
for v in 1 7 120; do
  : > "$TO_LOG"
  env -u SRC_STATUS_NO_GH PATH="$TOBIN:$FAKEBIN:$PATH" SRC_STATUS_GH_TIMEOUT="$v" bash "$SCRIPT" "$WS" >/dev/null 2>&1
  expect_contains "GH_TIMEOUT=$v honoured" "$(<"$TO_LOG")" "-k 2 $v "
done
# A stalled gh with a zero-ish bound is still contained (falls back to a real bound).
# SRC_STATUS_NO_GH: only 1 skips quietly; 0/empty/unset run gh; anything else warns and skips gh.
for v in 1 true yes 2 " 1"; do
  rm -f "$GH_FAKE_LOG"
  err_n="$(env SRC_STATUS_NO_GH="$v" PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" 2>&1 >/dev/null)"; rc=$?
  expect_eq "NO_GH='$v': exit 0" "$rc" 0
  expect_eq "NO_GH='$v': gh never invoked" "$([ -e "$GH_FAKE_LOG" ] && echo invoked || echo none)" none
  if [ "$v" != 1 ]; then expect_contains "NO_GH='$v': warns" "$err_n" "SRC_STATUS_NO_GH"; fi
done
for v in 0 ""; do
  : > "$GH_FAKE_LOG"
  err_n="$(env SRC_STATUS_NO_GH="$v" PATH="$FAKEBIN:$PATH" bash "$SCRIPT" "$WS" 2>&1 >/dev/null)"
  expect_contains "NO_GH='$v': gh runs" "$(<"$GH_FAKE_LOG")" "issue list"
  expect_not_contains "NO_GH='$v': no warning" "$err_n" "SRC_STATUS_NO_GH"
done

# ── Makefile target ──────────────────────────────────────────────────────────
mk_dry="$(make -n -C "$REPO" status 2>&1)"
expect_contains "make status runs the script" "$mk_dry" "scripts/src-status.sh"
expect_eq "status is listed in .PHONY" \
  "$(grep -cE '^\.PHONY:.*(^| )status( |$)' "$REPO/Makefile")" 1

echo "cases=$cases fail=$fail"
[ "$fail" -eq 0 ]
