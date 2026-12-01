# Sourced (never executed) by scripts that read workspace.conf. Defines wsconf_load.
#
# workspace.conf is plain KEY=VALUE, one per line; '#' starts a comment line and
# blank lines are ignored. Values may be wrapped in one pair of matching quotes.
# The file is parsed line by line and never sourced or evaluated.
#
# Precedence per key: environment (if the variable is set, even empty) > file > script default.
# Unknown keys warn and are ignored. A malformed line or an invalid value fails closed (exit 2)
# before the script does any work.
#
# Path: $WORKSPACE_CONF when non-empty (set-but-empty falls back to the default), else <root>/workspace.conf.
# A missing file is not an error.
#
# Caller sets WSCONF_PROG (name used in messages) before calling wsconf_load ROOT.

WSCONF_KEYS="WORKSPACE_OWNER HUMAN_MERGE_REMOTES AUTONOMOUS_MERGE_REMOTES DENY_STRINGS REQUIRED_REVIEWER_NOTE CHANGELOG_TZ DEFAULT_BRANCH"

wsconf_fail() { echo "$WSCONF_PROG: workspace.conf: $1" >&2; exit 2; }

# WSCONF_ZONEINFO_DIR: the IANA zone database. A constant, never read from the environment, so
# nothing outside this file can point zone checks elsewhere. Tests replace it in-process after
# sourcing, or in a test-only copy of the scripts; production never does.
WSCONF_ZONEINFO_DIR=/usr/share/zoneinfo
WSCONF_TZ_MAX=64

# wsconf_tz_ok NAME: 0 only when NAME is an IANA zone name whose file is a non-empty regular file
# inside the zoneinfo tree (a symlink is followed, but must resolve inside the tree). 1 otherwise.
# Rejected: empty, over 64 chars, any character outside [A-Za-z0-9_+-] and '/' (so whitespace,
# control characters, ':' prefixes, ',' rule-based TZ strings and '.' components), a leading, trailing or
# doubled '/', the posix/ and right/ prefixes (duplicates or leap-second zones), directories,
# empty files, names with no file (so rule-based TZ strings such as UTC0 fail), and symlinks that escape.
# A zone is accepted only when it names a regular file in the zoneinfo tree whose first four bytes are
# the TZif magic (so text files shipped beside the zones, such as leapseconds, are rejected). Whether a name such as
# EST5EDT is accepted depends on whether the installed zoneinfo database has a file of that name;
# some systems lack it, and then it is rejected.
# A missing database exits 2 (fail closed): existence cannot be verified, so there is no fallback.
wsconf_tz_ok() {
  local name=$1 real root
  [ "${#name}" -ge 1 ] && [ "${#name}" -le "$WSCONF_TZ_MAX" ] || return 1
  [[ $name =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] || return 1
  case $name in posix/*|right/*) return 1 ;; esac
  if [ ! -d "$WSCONF_ZONEINFO_DIR" ]; then
    echo "$WSCONF_PROG: zoneinfo database not found at $WSCONF_ZONEINFO_DIR; cannot verify timezone '$name' (no fallback)" >&2
    exit 2
  fi
  [ -f "$WSCONF_ZONEINFO_DIR/$name" ] || return 1
  real=$(realpath -e -- "$WSCONF_ZONEINFO_DIR/$name" 2>/dev/null) || return 1
  root=$(realpath -e -- "$WSCONF_ZONEINFO_DIR" 2>/dev/null) || return 1
  case $real in "$root"/*) ;; *) return 1 ;; esac
  [ -f "$real" ] && [ -s "$real" ] && [ "$(head -c 4 -- "$real" 2>/dev/null)" = TZif ]
}

# wsconf_valid KEY VALUE: 0 when VALUE is acceptable for KEY.
wsconf_valid() {
  local v=$2
  case $1 in
    WORKSPACE_OWNER)
      [[ -z $v || $v =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] ;;
    HUMAN_MERGE_REMOTES|AUTONOMOUS_MERGE_REMOTES)
      [[ -z $v || $v =~ ^[A-Za-z0-9.*-]+(,[A-Za-z0-9.*-]+)*$ ]] ;;
    DENY_STRINGS)
      [[ -z $v || $v =~ ^[^[:cntrl:],]+(,[^[:cntrl:],]+)*$ ]] ;;
    REQUIRED_REVIEWER_NOTE)
      [[ ${#v} -le 200 && ! $v =~ [[:cntrl:]] ]] ;;
    CHANGELOG_TZ)
      wsconf_tz_ok "$v" ;;
    DEFAULT_BRANCH)
      [[ $v =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$ && $v != *..* && $v != */ && $v != *//* ]] ;;
    *) return 1 ;;
  esac
}

# wsconf_load ROOT: sets each known key from the file unless the environment already sets it.
# Environment values for the keys are validated the same way as file values: an invalid one
# exits 2 before any work. An empty environment value is validated too (empty is valid only
# for keys whose validator allows it).
wsconf_load() {
  local root=$1 file line key val re_quoted_dq re_quoted_sq lineno=0
  file=${WORKSPACE_CONF:-$root/workspace.conf}
  re_quoted_dq='^"(.*)"$'
  re_quoted_sq="^'(.*)'$"

  local k
  for k in $WSCONF_KEYS; do
    if [[ -n ${!k+x} ]] && ! wsconf_valid "$k" "${!k}"; then
      wsconf_fail "invalid value for $k in the environment"
    fi
  done

  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    if [[ -z ${line//[[:space:]]/} || $line =~ ^[[:space:]]*# ]]; then continue; fi
    if [[ $line != *=* ]]; then wsconf_fail "line $lineno: expected KEY=VALUE"; fi
    key=${line%%=*}
    key=${key//[[:space:]]/}
    val=${line#*=}
    val=${val#"${val%%[![:space:]]*}"}
    val=${val%"${val##*[![:space:]]}"}
    if [[ $val =~ $re_quoted_dq || $val =~ $re_quoted_sq ]]; then val=${BASH_REMATCH[1]}; fi
    case " $WSCONF_KEYS " in
      *" $key "*) ;;
      *)
        echo "$WSCONF_PROG: warning: workspace.conf line $lineno: unknown key $key ignored" >&2
        continue ;;
    esac
    if ! wsconf_valid "$key" "$val"; then
      wsconf_fail "line $lineno: invalid value for $key"
    fi
    if [[ -z ${!key+x} ]]; then printf -v "$key" '%s' "$val"; fi
  done < "$file"
}
