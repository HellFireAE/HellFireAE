#!/usr/bin/env bash
# Tests for workspace.conf handling in scripts/changelog.sh and scripts/src-status.sh:
# missing file, unknown key, invalid value (fail closed), env-over-file precedence.
# Fixtures live under ${TMPDIR:-/dev/shm}; no network, no real gh.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CL="$HERE/changelog.sh"
SS="$HERE/src-status.sh"

cases=0
fail=0
pass() { cases=$((cases + 1)); }
bad() { cases=$((cases + 1)); fail=$((fail + 1)); echo "FAIL: $1" >&2; }
expect_eq() { if [ "$2" = "$3" ]; then pass; else bad "$1 (got: $2, want: $3)"; fi; }
expect_contains() { case "$2" in *"$3"*) pass ;; *) bad "$1 (missing: $3)" ;; esac; }
expect_not_contains() { case "$2" in *"$3"*) bad "$1 (unexpected: $3)" ;; *) pass ;; esac; }

ROOT="$(mktemp -d "${TMPDIR:-/dev/shm}/workspace-conf-test.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

# Keep the outer environment out of every case; each case sets what it needs.
unset CHANGELOG_TZ WORKSPACE_OWNER DEFAULT_BRANCH DENY_STRINGS WORKSPACE_CONF \
      HUMAN_MERGE_REMOTES AUTONOMOUS_MERGE_REMOTES REQUIRED_REVIEWER_NOTE SRC_STATUS_NO_GH
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
G=(git -c protocol.file.allow=always -c commit.gpgSign=false)

# A repo with one commit at 2026-01-02T03:00Z: 2026.01.01 in New York, 2026.01.02 in UTC.
mk_cl() {
  mkdir -p "$1"
  "${G[@]}" -C "$1" init -q -b main
  GIT_AUTHOR_DATE=2026-01-02T03:00:00Z GIT_COMMITTER_DATE=2026-01-02T03:00:00Z \
    "${G[@]}" -C "$1" commit -q --allow-empty -m "feat: Something"
}

# run_cl DIR [ENV=VAL...] -> runs changelog --stdout in DIR; sets OUT ERR RC
run_cl() {
  local d=$1; shift
  OUT="$(cd "$d" && env "$@" bash "$CL" --stdout 2>"$ROOT/err")"; RC=$?
  ERR="$(cat "$ROOT/err")"
}

# 1. Missing file: default New York day boundary, no warnings.
d="$ROOT/cl-missing"; mk_cl "$d"
run_cl "$d"
expect_eq "changelog: missing file exit" "$RC" 0
expect_contains "changelog: missing file uses default zone" "$OUT" "## 2026.01.01"
expect_not_contains "changelog: missing file is silent" "$ERR" "workspace.conf"

# 2. File sets CHANGELOG_TZ.
d="$ROOT/cl-file"; mk_cl "$d"; printf 'CHANGELOG_TZ=UTC\n' > "$d/workspace.conf"
run_cl "$d"
expect_eq "changelog: file zone exit" "$RC" 0
expect_contains "changelog: file zone UTC day" "$OUT" "## 2026.01.02"

# 3. Quoted values are unquoted; comments and blank lines are skipped.
printf '# comment\n\nCHANGELOG_TZ="UTC"\n' > "$d/workspace.conf"
run_cl "$d"
expect_contains "changelog: quoted value" "$OUT" "## 2026.01.02"

# 4. Env overrides file.
run_cl "$d" CHANGELOG_TZ=America/New_York
expect_contains "changelog: env over file" "$OUT" "## 2026.01.01"
expect_not_contains "changelog: env over file has no UTC day" "$OUT" "## 2026.01.02"

# 5. Unknown key warns and is ignored.
printf 'NOT_A_KEY=1\nCHANGELOG_TZ=UTC\n' > "$d/workspace.conf"
run_cl "$d"
expect_eq "changelog: unknown key exit" "$RC" 0
expect_contains "changelog: unknown key warns" "$ERR" "unknown key NOT_A_KEY"
expect_contains "changelog: unknown key still applies others" "$OUT" "## 2026.01.02"

# 6. Invalid value fails closed and writes nothing.
printf 'CHANGELOG_TZ=Not/AZone\n' > "$d/workspace.conf"
rm -f "$d/CHANGELOG.md"
run_cl "$d"
expect_eq "changelog: invalid zone exit 2" "$RC" 2
expect_contains "changelog: invalid zone message" "$ERR" "invalid value for CHANGELOG_TZ"
expect_eq "changelog: invalid zone writes nothing" "$(test -e "$d/CHANGELOG.md" && echo yes || echo no)" "no"

# 7. A line without '=' fails closed.
printf 'CHANGELOG_TZ UTC\n' > "$d/workspace.conf"
run_cl "$d"
expect_eq "changelog: malformed line exit 2" "$RC" 2
expect_contains "changelog: malformed line message" "$ERR" "expected KEY=VALUE"

# 8. Env zone that is invalid fails closed, even when the file holds a valid zone.
printf 'CHANGELOG_TZ=UTC\n' > "$d/workspace.conf"
run_cl "$d" CHANGELOG_TZ=Not/AZone
expect_eq "changelog: invalid env zone exit 2" "$RC" 2
expect_contains "changelog: invalid env zone message" "$ERR" "invalid value for CHANGELOG_TZ"

# src-status: fake gh that logs its calls, one GitHub submodule.
FAKE="$ROOT/fakebin"; mkdir -p "$FAKE"
cat > "$FAKE/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_FAKE_LOG"
echo 0
SH
chmod +x "$FAKE/gh"
W="$ROOT/ws"; mkdir -p "$W/src"
"${G[@]}" -C "$W" init -q -b main
mkdir -p "$ROOT/remote-x" && "${G[@]}" -C "$ROOT/remote-x" init -q -b main
"${G[@]}" -C "$ROOT/remote-x" commit -q --allow-empty -m "feat: remote"
"${G[@]}" -C "$W" submodule add -q "$ROOT/remote-x" src/x >/dev/null 2>&1 || echo "fixture: submodule add failed" >&2
"${G[@]}" -C "$W" config -f .gitmodules submodule.src/x.url git@github.com:o/x.git
"${G[@]}" -C "$W" add .gitmodules && "${G[@]}" -C "$W" commit -q -m "chore: fixture" >/dev/null 2>&1

ss() { # ss [ENV=VAL...] -> runs src-status on $W with fake gh on PATH
  GH_FAKE_LOG="$ROOT/gh.log" PATH="$FAKE:$PATH" env "$@" bash "$SS" "$W" >"$ROOT/ss.out" 2>"$ROOT/ss.err"; SS_RC=$?
  SS_OUT="$(cat "$ROOT/ss.out")"; SS_ERR="$(cat "$ROOT/ss.err")"
  SS_GH="$(cat "$ROOT/gh.log" 2>/dev/null || true)"
}

# 9. WORKSPACE_OWNER from file: a different owner scopes gh out; the matching owner keeps it.
rm -f "$ROOT/gh.log"; printf 'WORKSPACE_OWNER=other\n' > "$W/workspace.conf"
ss
expect_eq "src-status: owner mismatch exit" "$SS_RC" 0
expect_eq "src-status: owner mismatch skips gh" "$SS_GH" ""
printf 'WORKSPACE_OWNER=o\n' > "$W/workspace.conf"
rm -f "$ROOT/gh.log"; ss
expect_contains "src-status: owner match queries gh" "$SS_GH" "o/x"

# 10. Env WORKSPACE_OWNER overrides the file.
printf 'WORKSPACE_OWNER=o\n' > "$W/workspace.conf"
rm -f "$ROOT/gh.log"; ss WORKSPACE_OWNER=other
expect_eq "src-status: env owner over file skips gh" "$SS_GH" ""

# 11. Invalid owner, branch and unknown key handling.
printf 'WORKSPACE_OWNER=-bad\n' > "$W/workspace.conf"; ss
expect_eq "src-status: invalid owner exit 2" "$SS_RC" 2
expect_contains "src-status: invalid owner message" "$SS_ERR" "invalid value for WORKSPACE_OWNER"
printf 'DEFAULT_BRANCH=a..b\n' > "$W/workspace.conf"; ss
expect_eq "src-status: invalid branch exit 2" "$SS_RC" 2
expect_contains "src-status: invalid branch message" "$SS_ERR" "invalid value for DEFAULT_BRANCH"
printf 'BOGUS=1\n' > "$W/workspace.conf"; ss
expect_eq "src-status: unknown key exit 0" "$SS_RC" 0
expect_contains "src-status: unknown key warns" "$SS_ERR" "unknown key BOGUS"
rm -f "$W/workspace.conf"; ss
expect_eq "src-status: missing file exit 0" "$SS_RC" 0

# check-deny: tracked files are checked against DENY_STRINGS; untracked files are not.
CD="$ROOT/deny"; mkdir -p "$CD"; "${G[@]}" -C "$CD" init -q -b main
printf 'hello\n' > "$CD/ok.txt"; printf 'contains Forbidden-Term here\n' > "$CD/bad.txt"
"${G[@]}" -C "$CD" add ok.txt && "${G[@]}" -C "$CD" commit -q -m "feat: ok"
cdeny() { (cd "$CD" && env "$@" bash "$HERE/check-deny.sh" >"$ROOT/cd.out" 2>"$ROOT/cd.err"); CD_RC=$?; CD_OUT="$(cat "$ROOT/cd.out" "$ROOT/cd.err")"; }
cdeny
expect_eq "check-deny: empty list passes" "$CD_RC" 0
printf 'DENY_STRINGS=forbidden-term\n' > "$CD/workspace.conf"
cdeny
expect_eq "check-deny: untracked match not checked" "$CD_RC" 0
"${G[@]}" -C "$CD" add bad.txt && "${G[@]}" -C "$CD" commit -q -m "feat: bad"
cdeny
expect_eq "check-deny: tracked match fails" "$CD_RC" 1
expect_contains "check-deny: names the file" "$CD_OUT" "bad.txt"
cdeny DENY_STRINGS=
expect_eq "check-deny: env empty overrides file" "$CD_RC" 0
cdeny DENY_STRINGS=nothing-here-zz
expect_eq "check-deny: env term without hits passes" "$CD_RC" 0
printf 'DENY_STRINGS=ok\x01x\n' > "$CD/workspace.conf"
cdeny
expect_eq "check-deny: control char in list fails closed" "$CD_RC" 2

# Env-invalid values fail closed for every validated key (Teacher finding 1), as file values do.
long200=$(printf 'a%.0s' $(seq 1 201))
d="$ROOT/cl-envbad"; mk_cl "$d"
run_cl "$d" CHANGELOG_TZ=Not/AZone
expect_eq "env-invalid: CHANGELOG_TZ exit 2" "$RC" 2
expect_contains "env-invalid: CHANGELOG_TZ message" "$ERR" "invalid value for CHANGELOG_TZ"
run_cl "$d" CHANGELOG_TZ=
expect_eq "env-invalid: empty CHANGELOG_TZ exit 2" "$RC" 2
rm -f "$W/workspace.conf"
ss WORKSPACE_OWNER=-bad
expect_eq "env-invalid: WORKSPACE_OWNER exit 2" "$SS_RC" 2
expect_contains "env-invalid: WORKSPACE_OWNER message" "$SS_ERR" "invalid value for WORKSPACE_OWNER"
ss DEFAULT_BRANCH=a..b
expect_eq "env-invalid: DEFAULT_BRANCH exit 2" "$SS_RC" 2
expect_contains "env-invalid: DEFAULT_BRANCH message" "$SS_ERR" "invalid value for DEFAULT_BRANCH"
ss HUMAN_MERGE_REMOTES='a b'
expect_eq "env-invalid: HUMAN_MERGE_REMOTES exit 2" "$SS_RC" 2
expect_contains "env-invalid: HUMAN_MERGE_REMOTES message" "$SS_ERR" "invalid value for HUMAN_MERGE_REMOTES"
ss AUTONOMOUS_MERGE_REMOTES='a,,b'
expect_eq "env-invalid: AUTONOMOUS_MERGE_REMOTES exit 2" "$SS_RC" 2
expect_contains "env-invalid: AUTONOMOUS_MERGE_REMOTES message" "$SS_ERR" "invalid value for AUTONOMOUS_MERGE_REMOTES"
ss REQUIRED_REVIEWER_NOTE="$long200"
expect_eq "env-invalid: REQUIRED_REVIEWER_NOTE exit 2" "$SS_RC" 2
expect_contains "env-invalid: REQUIRED_REVIEWER_NOTE message" "$SS_ERR" "invalid value for REQUIRED_REVIEWER_NOTE"
cdeny DENY_STRINGS=$'ok\x01x'
expect_eq "env-invalid: DENY_STRINGS control char exit 2" "$CD_RC" 2
expect_contains "env-invalid: DENY_STRINGS message" "$CD_OUT" "invalid value for DENY_STRINGS"
# Valid env values still pass.
ss DEFAULT_BRANCH=release/1.x
expect_eq "env-valid: DEFAULT_BRANCH accepted" "$SS_RC" 0

# check-deny skips the config files themselves: they may list the terms (Teacher finding 3).
CD2="$ROOT/deny2"; mkdir -p "$CD2"; "${G[@]}" -C "$CD2" init -q -b main
printf 'DENY_STRINGS=forbidden-term\n' > "$CD2/workspace.conf"
printf 'DENY_STRINGS=forbidden-term\n' > "$CD2/workspace.conf.example"
"${G[@]}" -C "$CD2" add workspace.conf workspace.conf.example && "${G[@]}" -C "$CD2" commit -q -m "chore: config"
(cd "$CD2" && bash "$HERE/check-deny.sh" >"$ROOT/cd2.out" 2>&1); expect_eq "check-deny: tracked config files skipped" "$?" 0
printf 'forbidden-term here\n' > "$CD2/notes.txt"; "${G[@]}" -C "$CD2" add notes.txt && "${G[@]}" -C "$CD2" commit -q -m "feat: notes"
(cd "$CD2" && bash "$HERE/check-deny.sh" >"$ROOT/cd2.out" 2>&1); expect_eq "check-deny: other tracked file still checked" "$?" 1

# ---- CHANGELOG_TZ zone validation (fail closed). Red-first: these define the contract. ----
# The zoneinfo directory is a constant in the library and is never read from the environment.
# Validator tests source the library and replace WSCONF_ZONEINFO_DIR in-process after sourcing.
# Subprocess tests use a copy of scripts/ whose library line points at a fixture (test double).
# The fixture stands in for names this machine's tzdata lacks (posix/, right/, EST5EDT, US/Eastern).
ZI="$ROOT/zi"
mkdir -p "$ZI/America" "$ZI/Empty" "$ZI/Escape" "$ZI/US" "$ZI/posix" "$ZI/right" "$ROOT/outside"
cp /usr/share/zoneinfo/UTC "$ZI/UTC"
cp /usr/share/zoneinfo/America/New_York "$ZI/America/New_York"
cp /usr/share/zoneinfo/America/New_York "$ZI/EST5EDT"
cp /usr/share/zoneinfo/UTC "$ZI/posix/UTC"
cp /usr/share/zoneinfo/UTC "$ZI/right/UTC"
: > "$ZI/Empty/Empty"
# A TZif-headed target outside the tree, so containment (not the magic check) is what rejects the symlink.
printf 'TZif bytes outside the zoneinfo tree\n' > "$ROOT/outside/zone"
ln -s "$ROOT/outside/zone" "$ZI/Escape/Zone"
ln -s ../America/New_York "$ZI/US/Eastern"
# Non-zone regular files that tzdata ships beside the zones: none starts with the TZif magic.
printf 'Leap 2016 Dec 31 23:59:60 + S\n' > "$ZI/leapseconds"
printf '# tzdata text\nZone America/New_York\n' > "$ZI/tzdata.zi"
printf 'AD\t+4230+00131\tEurope/Andorra\n' > "$ZI/zone1970.tab"
mkdir -p "$ZI/Text" && printf 'Not a zone file\n' > "$ZI/Text/Zone"

# zone_verdict NAME: accept | reject | exitN, from the validator run in-process against $ZI.
zone_verdict() {
  ( WSCONF_PROG=t; . "$HERE/lib/workspace-conf.sh"; WSCONF_ZONEINFO_DIR="$ZI"; wsconf_tz_ok "$1" ) >/dev/null 2>&1; rc=$?
  case $rc in 0) echo accept ;; 1) echo reject ;; *) echo "exit$rc" ;; esac
}
expect_zone() { expect_eq "zone $1" "$(zone_verdict "$2")" "$3"; }

expect_zone "plain name" "America/New_York" accept
expect_zone "UTC" "UTC" accept
expect_zone "name with digits that is a file" "EST5EDT" accept
expect_zone "in-tree symlink resolves inside the tree" "US/Eastern" accept
expect_zone "empty" "" reject
expect_zone "leading space" " UTC" reject
expect_zone "trailing space" "UTC " reject
expect_zone "trailing tab" $'UTC\t' reject
expect_zone "trailing newline" $'UTC\n' reject
expect_zone "trailing CR" $'UTC\r' reject
expect_zone "leading slash" "/America/New_York" reject
expect_zone "colon-prefixed POSIX form" ":America/New_York" reject
expect_zone "rule-based TZ string with no file (offset)" "UTC0" reject
expect_zone "rule-based TZ string with no file (rules)" "EST5EDT,M3.2.0,M11.1.0" reject
expect_zone "trailing slash" "America/New_York/" reject
expect_zone "double slash" "America//New_York" reject
expect_zone "single dot" "." reject
expect_zone "double dot" ".." reject
expect_zone "dot-dot traversal" "America/../America/New_York" reject
expect_zone "dot-slash prefix" "./UTC" reject
expect_zone "escape from zoneinfo" "../zi/UTC" reject
expect_zone "directory" "America" reject
expect_zone "empty regular file" "Empty/Empty" reject
expect_zone "symlink out of the tree" "Escape/Zone" reject
expect_zone "posix/ prefix" "posix/UTC" reject
expect_zone "right/ prefix" "right/UTC" reject
expect_zone "wrong-case directory" "america/New_York" reject
expect_zone "wrong-case zone" "utc" reject
expect_zone "unknown zone" "Not/AZone" reject
expect_zone "overlong (300 chars)" "$(printf 'A%.0s' {1..300})" reject
expect_zone "leapseconds is a text file, not a zone" "leapseconds" reject
expect_zone "tzdata.zi is a text file, not a zone" "tzdata.zi" reject
expect_zone "zone1970.tab is a text file, not a zone" "zone1970.tab" reject
expect_zone "text file in a subdirectory" "Text/Zone" reject

# Missing database: the validator exits 2 and names the directory. No fallback.
out="$( (WSCONF_PROG=t; . "$HERE/lib/workspace-conf.sh"; WSCONF_ZONEINFO_DIR="$ROOT/no-such-zi"; wsconf_tz_ok UTC) 2>&1 )"; rc=$?
expect_eq "validator: missing database exits 2" "$rc" 2
expect_contains "validator: missing database is named" "$out" "zoneinfo database not found at $ROOT/no-such-zi"

# mk_double NAME DIR: copy of scripts/ whose library points at DIR. DBL_CL is the copy's changelog.sh.
mk_double() {
  local t="$ROOT/double-$1"
  rm -rf "$t"; mkdir -p "$t"; cp -R "$HERE/." "$t/"
  sed -i "s|^WSCONF_ZONEINFO_DIR=/usr/share/zoneinfo\$|WSCONF_ZONEINFO_DIR=$2|" "$t/lib/workspace-conf.sh"
  grep -q "^WSCONF_ZONEINFO_DIR=$2\$" "$t/lib/workspace-conf.sh" || bad "double $1: library line not replaced"
  DBL_CL="$t/changelog.sh"
}
run_dbl() { local d=$1; shift; OUT="$(cd "$d" && env "$@" bash "$DBL_CL" --stdout 2>"$ROOT/err")"; RC=$?; ERR="$(cat "$ROOT/err")"; }

# Missing database through changelog: default zone, env zone and file zone all exit 2, no fallback.
mk_double nozi "$ROOT/no-zoneinfo"
d="$ROOT/cl-nozi"; mk_cl "$d"
run_dbl "$d"
expect_eq "no-zoneinfo: default zone exit 2 (no silent UTC)" "$RC" 2
expect_contains "no-zoneinfo: default zone names the database" "$ERR" "zoneinfo database not found at $ROOT/no-zoneinfo"
expect_eq "no-zoneinfo: default zone prints nothing" "$(printf %s "$OUT" | wc -c)" 0
run_dbl "$d" CHANGELOG_TZ=Not/AZone
expect_eq "no-zoneinfo: env zone exit 2" "$RC" 2
printf 'CHANGELOG_TZ=UTC\n' > "$d/workspace.conf"
run_dbl "$d"
expect_eq "no-zoneinfo: file zone exit 2" "$RC" 2
expect_contains "no-zoneinfo: file zone names the database" "$ERR" "zoneinfo database not found"
rm -f "$d/workspace.conf"

# The environment cannot inject a zoneinfo directory: a fake Not/AZone in the env must not pass.
FAKE="$ROOT/fake-zi"; mkdir -p "$FAKE/Not"; printf "TZif-looking non-empty file\n" > "$FAKE/Not/AZone"
d="$ROOT/cl-inject"; mk_cl "$d"
run_cl "$d" WSCONF_ZONEINFO_DIR="$FAKE" CHANGELOG_TZ=Not/AZone
expect_eq "env cannot inject zoneinfo dir: exit 2" "$RC" 2
expect_eq "env cannot inject zoneinfo dir: no stdout" "$(printf %s "$OUT" | wc -c)" 0

# End to end on the production database: each accepted zone moves the 2026-01-02T03:00Z commit
# to the day its local clock gives. Names this machine's tzdata lacks (EST5EDT, US/Eastern) are
# covered by the validator sweep only: date conversion reads the real database, so a fixture
# cannot prove it.
e2e_ok() { # e2e_ok ZONE DAY
  local d="$ROOT/e2e-$(printf %s "$1" | tr -c 'A-Za-z0-9' _)"
  mk_cl "$d"; run_cl "$d" CHANGELOG_TZ="$1"
  expect_eq "e2e $1: exit 0" "$RC" 0
  expect_contains "e2e $1: commit lands on $2" "$OUT" "## $2"
}
e2e_ok America/New_York 2026.01.01
e2e_ok UTC 2026.01.02
e2e_ok Etc/GMT+5 2026.01.01
e2e_ok Etc/GMT-14 2026.01.02

# The environment cannot redirect date conversion either: a TZDIR holding a different
# America/New_York (UTC content) must not change the answer. The conversion uses the validated tree.
TZD="$ROOT/tzdir-fake"; mkdir -p "$TZD/America"; cp /usr/share/zoneinfo/UTC "$TZD/America/New_York"
d="$ROOT/cl-tzdir"; mk_cl "$d"
run_cl "$d" TZDIR="$TZD" CHANGELOG_TZ=America/New_York
expect_eq "env cannot redirect date conversion: exit 0" "$RC" 0
expect_contains "env cannot redirect date conversion: still 2026.01.01" "$OUT" "## 2026.01.01"

# End to end: rejected spellings exit 2 with no output and no date heading.
i=0; for z in ':America/New_York' '/America/New_York' 'posix/America/New_York' 'UTC0' 'EST5EDT,M3.2.0,M11.1.0'; do i=$((i + 1))
  d="$ROOT/e2e-rej-$i"; mk_cl "$d"; run_cl "$d" CHANGELOG_TZ="$z"
  expect_eq "e2e reject $z: exit 2" "$RC" 2
  expect_eq "e2e reject $z: no output" "$(printf %s "$OUT" | wc -c)" 0
done

# Mutation check. Each mutant is a copy of scripts/ with one defence removed. A mutant is killed
# when the probe no longer gets the required exit code; a surviving mutant fails the suite.
mk_mutant() { # mk_mutant NAME ZIDIR -e SED_EXPR...  -> MUT_CL
  local t="$ROOT/mut-$1" zi=$2; shift 2
  rm -rf "$t"; mkdir -p "$t"; cp -R "$HERE/." "$t/"
  sed -i "$@" "$t/lib/workspace-conf.sh"
  sed -i "s|^WSCONF_ZONEINFO_DIR=/usr/share/zoneinfo\$|WSCONF_ZONEINFO_DIR=$zi|" "$t/lib/workspace-conf.sh"
  MUT_CL="$t/changelog.sh"
}
expect_killed() { if [ "$2" = "$3" ]; then bad "mutant survived: $1 (exit $2)"; else pass; fi; }

mk_mutant skip-validation /usr/share/zoneinfo -e '/^wsconf_tz_ok() {$/a\  return 0'
d="$ROOT/cl-m1"; mk_cl "$d"
OUT="$(cd "$d" && CHANGELOG_TZ=/America/New_York bash "$MUT_CL" --stdout 2>/dev/null)"; RC=$?
expect_killed "skip-validation (probe /America/New_York)" "$RC" 2

mk_mutant env-honoured /usr/share/zoneinfo -e 's|^WSCONF_ZONEINFO_DIR=/usr/share/zoneinfo$|WSCONF_ZONEINFO_DIR="${WSCONF_ZONEINFO_DIR:-/usr/share/zoneinfo}"|'
d="$ROOT/cl-m2"; mk_cl "$d"
OUT="$(cd "$d" && WSCONF_ZONEINFO_DIR="$FAKE" CHANGELOG_TZ=Not/AZone bash "$MUT_CL" --stdout 2>/dev/null)"; RC=$?
expect_killed "env-honoured zoneinfo dir (probe Not/AZone via env)" "$RC" 2

t="$ROOT/mut-tzdir"; rm -rf "$t"; mkdir -p "$t"; cp -R "$HERE/." "$t/"
sed -i 's|TZDIR="\$WSCONF_ZONEINFO_DIR" ||' "$t/changelog.sh"
d="$ROOT/cl-m6"; mk_cl "$d"
OUT="$(cd "$d" && TZDIR="$TZD" CHANGELOG_TZ=America/New_York bash "$t/changelog.sh" --stdout 2>/dev/null)"; RC=$?
case $OUT in *"## 2026.01.01"*) bad "mutant survived: unpinned TZDIR for date conversion" ;; *) pass ;; esac

mk_mutant no-prefix-check "$ZI" -e '/posix\/\*|right\/\*/d'
d="$ROOT/cl-m3"; mk_cl "$d"
OUT="$(cd "$d" && CHANGELOG_TZ=posix/UTC bash "$MUT_CL" --stdout 2>/dev/null)"; RC=$?
expect_killed "no posix/right prefix rejection (probe posix/UTC)" "$RC" 2

# The TZif check subsumes the empty-file check (an empty file has no magic), so both are removed together.
mk_mutant no-content-check "$ZI" -e 's/ && \[ -s "\$real" \]//' -e 's/ && \[ "\$(head -c 4 -- "\$real" 2>\/dev\/null)" = TZif \]//'
d="$ROOT/cl-m4"; mk_cl "$d"
OUT="$(cd "$d" && CHANGELOG_TZ=Empty/Empty bash "$MUT_CL" --stdout 2>/dev/null)"; RC=$?
expect_killed "no empty-file or TZif check (probe Empty/Empty)" "$RC" 2
mk_mutant no-tzif-check "$ZI" -e 's/ && \[ "\$(head -c 4 -- "\$real" 2>\/dev\/null)" = TZif \]//'
d="$ROOT/cl-m6"; mk_cl "$d"
OUT="$(cd "$d" && CHANGELOG_TZ=leapseconds bash "$MUT_CL" --stdout 2>/dev/null)"; RC=$?
expect_killed "no TZif magic check (probe leapseconds)" "$RC" 2

mk_mutant no-symlink-containment "$ZI" -e 's/^  case \$real in .*$//'
d="$ROOT/cl-m5"; mk_cl "$d"
OUT="$(cd "$d" && CHANGELOG_TZ=Escape/Zone bash "$MUT_CL" --stdout 2>/dev/null)"; RC=$?
expect_killed "no symlink containment (probe Escape/Zone)" "$RC" 2

echo "workspace-conf.test.sh: $((cases - fail))/$cases passed"
if [ "$fail" -ne 0 ]; then echo "FAILED: $fail of $cases checks" >&2; exit 1; fi
