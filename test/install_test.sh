#!/bin/bash
# Sandbox tests for install.sh. Nothing here touches the real home folder, the
# real launchd, or the real Rex server: every run uses REX_KIT_HOME, a stand-in
# rex and a stand-in launchctl, inside one temp folder that is deleted at the end.
#
# The stand-in rex answers every subcommand itself except `config check`. That
# one is handed to the real Rex binary (read-only: it loads a config file and
# reports) when the file lives inside the sandbox; without a real Rex it is
# emulated, and the cases that need real Lua semantics print SKIP.
set -u
# Only explicit test cases may select a non-default store or enable the fake smoke.
unset XDG_CONFIG_HOME REX_PANE_THEME_STORE REX_KIT_LIVE_SMOKE

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
REPO=$(dirname "$HERE")
INSTALL="$REPO/install.sh"
MODULE="$REPO/lua/pane-theme.lua"

# A missing md5 must stop the run: an empty digest would make the md5 checks vacuous.
MODULE_MD5=$(md5 -q "$MODULE" 2>/dev/null)
case "$MODULE_MD5" in
  *[!0123456789abcdef]*|"") echo "error: cannot compute the md5 of the module (is md5 on PATH?)" >&2; exit 1 ;;
esac
[ "${#MODULE_MD5}" = 32 ] || { echo "error: md5 of the module is not 32 hex digits: '$MODULE_MD5'" >&2; exit 1; }

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/rex-kit-test-XXXXXX") || { echo "cannot create the sandbox" >&2; exit 1; }
SANDBOX=$(cd "$SANDBOX" && pwd -P) || exit 1
case "$(basename "$SANDBOX")" in rex-kit-test-*) ;; *) echo "unexpected sandbox name: $SANDBOX" >&2; exit 1 ;; esac

cleanup() {
  # Only the folder this run created, by name; read-only folders in it (a case's fixtures, or staged copies
  # an installer failed to remove) are made writable first, inside the sandbox only.
  case "$(basename "$SANDBOX")" in
    rex-kit-test-*) find "$SANDBOX" -type d ! -perm -u+rwx -exec chmod u+rwx {} \; 2>/dev/null; rm -rf "$SANDBOX" ;;
  esac
}
trap cleanup EXIT

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL: %s\n' "$1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass; else fail "$d"; fi; }
check_not() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$d"; else pass; fi; }
equal() { if [ "$2" = "$3" ]; then pass; else fail "$1 (expected '$3', got '$2')"; fi; }

# The real Rex, used read-only for `config check`; empty when not installed.
REAL_REX=""
for cand in "$HOME/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex" \
            "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"; do
  if [ -x "$cand" ]; then REAL_REX="$cand"; break; fi
done
# need_real <what>: true when the real Rex is there; else prints SKIP.
need_real() {
  if [ -n "$REAL_REX" ]; then return 0; fi
  echo "  SKIP: $1 (needs the real Rex for config check)"
  return 1
}

# --- stand-ins ------------------------------------------------------------------
mkdir -p "$SANDBOX/bin" "$SANDBOX/tmp" || exit 1

cat > "$SANDBOX/bin/rex" <<'EOF'
#!/bin/bash
# Stand-in rex. Only `config check` may reach the real binary, and only for a file
# inside the sandbox; every other subcommand is answered here or refused.
printf '%s\n' "$*" >> "$STUB_STATE/rex.log"
[ "${1:-}" = "--autostart=false" ] && shift
cmd="${1:-}"
block_suffix() { if [ "${STUB_BLOCK_UTF8:-0}" = 1 ]; then printf '\303\251'; fi; }
case "$cmd" in
  config)
    case "${2:-}" in
      check)
        printf 'check REX_CONFIG=%s\n' "${REX_CONFIG:-}" >> "$STUB_STATE/rex.log"
        # What a staged config folder holds (and every symbolic link in it), for the staging tests.
        case "${REX_CONFIG:-}" in */conf/init.lua)
          ls -A "${REX_CONFIG%/init.lua}" >> "$STUB_STATE/staged.ls"
          find "${REX_CONFIG%/init.lua}" -type l >> "$STUB_STATE/staged.links" ;;
        esac
        n=$(cat "$STUB_STATE/check_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/check_n"
        # The Nth check waits (at most 10 s) until the test leaves check_release.
        if [ "${STUB_CHECK_HANG_NTH:-0}" = "$n" ]; then
          : > "$STUB_STATE/check_hang"; i=0
          while [ ! -f "$STUB_STATE/check_release" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
        fi
        if [ "${STUB_CHECK_FAIL:-0}" = 1 ] || [ "${STUB_CHECK_FAIL_NTH:-0}" = "$n" ]; then
          echo "stub: init.lua:1: syntax error"; exit 1
        fi
        if [ "${STUB_RESTRICT_STAGE_NTH:-0}" = "$n" ]; then
          case "${REX_CONFIG:-}" in
            "$STUB_SANDBOX"/*/conf/init.lua)
              dir="${REX_CONFIG%/init.lua}/stage-fixture"
              mkdir -p "$dir/child" && : > "$dir/child/file" && chmod 600 "$dir/child" "$dir" || exit 98 ;;
          esac
        fi
        json=0; for a in "$@"; do [ "$a" = "--json" ] && json=1; done
        case "${REX_CONFIG:-}" in
          "$STUB_SANDBOX"/*)
            if [ -n "${STUB_REAL_REX:-}" ]; then
              if [ "$json" = 1 ]; then exec "$STUB_REAL_REX" --autostart=false config check --json; fi
              exec "$STUB_REAL_REX" --autostart=false config check
            fi
            have=0
            grep -v -E '^[[:space:]]*--' "$REX_CONFIG" 2>/dev/null | grep -q -E 'require.*pane-theme.*setup' && have=1 ;;
          *) have=1 ;;
        esac
        if [ "$json" = 1 ]; then
          names=""
          [ "$have" = 1 ] && names="pane_theme session_theme pane_theme_favorite pane_theme_unfavorite pane_theme_watch_restart"
          # The uninstall probe registers this action when it runs; STUB_NO_CANARY=1 plays a probe that did not.
          if [ "${STUB_NO_CANARY:-0}" != 1 ] && grep -q -F rex_kit_probe_ready "$REX_CONFIG" 2>/dev/null; then names="rex_kit_probe_ready $names"; fi
          if [ -n "$names" ]; then
            printf '{\n  "actions": [\n'
            sep=""
            for nm in $names; do
              printf '%s    {\n      "name": "%s",\n      "kind": "lua"\n    }' "$sep" "$nm"; sep=$',\n'
            done
            printf '\n  ],\n  "diagnostics": []\n}\n'
          else
            printf '{\n  "actions": [],\n  "diagnostics": []\n}\n'
          fi
        elif [ "$have" = 1 ]; then echo "actions: 5"; else echo "actions: 0"; fi
        exit 0 ;;
      reload)
        [ "${STUB_RELOAD_FAIL:-0}" = 1 ] && { echo "stub: reload failed"; exit 1; }
        g=$(cat "$STUB_STATE/gen" 2>/dev/null || echo 1); echo $((g + 1)) > "$STUB_STATE/gen"
        # A server that reads another file reloads that one: its hash does not follow our edit.
        if [ "${STUB_SERVER_READS_OTHER:-0}" != 1 ]; then md5 -q "${STUB_CONFIG_PATH:-/nonexistent}" > "$STUB_STATE/hash" 2>/dev/null; fi
        exit 0 ;;
    esac ;;
  api)
    if [ "${2:-}" = call ] && [ "${3:-}" = server.status ]; then
      [ "${STUB_SERVER_UP:-0}" = 1 ] || exit 1
      n=$(cat "$STUB_STATE/status_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/status_n"
      # The call fails always, or only the Nth time.
      { [ "${STUB_STATUS_FAIL:-0}" = 1 ] || [ "${STUB_STATUS_FAIL_NTH:-0}" = "$n" ]; } && { echo "stub: status failed" >&2; exit 1; }
      g=$(cat "$STUB_STATE/gen" 2>/dev/null || echo 1); h=$(cat "$STUB_STATE/hash" 2>/dev/null || echo start)
      # The Nth reply has an empty hash (no config), or a generation past any shell integer.
      [ "${STUB_STATUS_EMPTY_HASH_NTH:-0}" = "$n" ] && h=""
      [ "${STUB_STATUS_BIGGEN_NTH:-0}" = "$n" ] && g=18446744073709551615
      # Malformed metadata, then the same data in other JSON layouts.
      case "${STUB_STATUS_BAD:-}" in
        nogen) printf '{"pid":1,"config":{"hash":"%s"}}\n' "$h"; exit 0 ;;
        strgen) printf '{"pid":1,"config":{"generation":"%s","hash":"%s"}}\n' "$g" "$h"; exit 0 ;;
        floatgen) printf '{"pid":1,"config":{"generation":%s.5,"hash":"%s"}}\n' "$g" "$h"; exit 0 ;;
        nohash) printf '{"pid":1,"config":{"generation":%s}}\n' "$g"; exit 0 ;;
        numhash) printf '{"pid":1,"config":{"generation":%s,"hash":7}}\n' "$g"; exit 0 ;;
      esac
      instance='"instance_id":"test-instance",'
      case "${STUB_INSTANCE_BAD:-}" in
        missing) instance='' ;;
        nonstring) instance='"instance_id":17,' ;;
        empty) instance='"instance_id":"",' ;;
        changed) [ "$n" = 1 ] || instance='"instance_id":"another-instance",' ;;
        newline) [ "$n" = 1 ] || instance='"instance_id":"test-instance\n",' ;;
      esac
      case "${STUB_STATUS_FORMAT:-compact}" in
        reordered) printf '{"config":{"hash":"%s","generation":%s},%s"pid":1}\n' "$h" "$g" "$instance" ;;
        pretty) printf '{\n  %s\n  "pid": 1,\n  "config": {\n    "generation": %s,\n    "hash": "%s"\n  }\n}\n' "$instance" "$g" "$h" ;;
        extra) printf '{%s"pid":1,"config":{"generation":%s,"loaded_at":"x","hash":"%s"}}\n' "$instance" "$g" "$h" ;;
        *) printf '{%s"pid":1,"config":{"generation":%s,"hash":"%s"}}\n' "$instance" "$g" "$h" ;;
      esac
      exit 0
    fi ;;
  server)
    [ "${2:-}" = status ] || exit 97
    # STUB_SERVER_STATUS_FAIL=1: the server is up, but `server status` fails this time.
    [ "${STUB_SERVER_STATUS_FAIL:-0}" = 1 ] && exit 1
    if [ -n "${STUB_SERVER_STATUS_FAIL_NTH:-}" ]; then
      n=$(cat "$STUB_STATE/server_status_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/server_status_n"
      [ "$STUB_SERVER_STATUS_FAIL_NTH" = "$n" ] && exit 1
    fi
    [ "${STUB_SERVER_UP:-0}" = 1 ] && exit 0
    exit 1 ;;
  version)
    [ "${STUB_VERSION_FAIL:-0}" = 1 ] && exit 1
    echo "rex 0.0.0-stub"; exit 0 ;;
  actions)
    echo "pane_theme   Pane: Set Theme"; exit 0 ;;
  new)
    n=$(cat "$STUB_STATE/sessions_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/sessions_n"
    echo "SESSION-FULL-ID-$n" >> "$STUB_STATE/sessions"
    printf '{"session_id": "SESSION-FULL-ID-%s", "block_id": "block:B%s%s"}\n' "$n" "$n" "$(block_suffix)"
    exit 0 ;;
  do)
    [ "${STUB_DO_FAIL:-0}" = 1 ] && { echo "stub: do failed"; exit 1; }
    theme=""; blk=""; prev=""
    for a in "$@"; do
      case "$a" in theme=*) theme="${a#theme=}" ;; esac
      [ "$prev" = "-b" ] && blk="$a"
      prev="$a"
    done
    case "${XDG_CONFIG_HOME:-}" in /*) config="$XDG_CONFIG_HOME" ;; *) config="$HOME/.config" ;; esac
    sp="${REX_PANE_THEME_STORE:-$config/rex/pane-themes.json}"
    case "$sp" in "$HOME"/*) ;; *) exit 98 ;; esac
    sd="${sp%.json}.d"
    # Use literal encodings of the fixture's colon, uppercase B and optional UTF-8 suffix.
    n=$(cat "$STUB_STATE/sessions_n") || exit 98
    case "$n" in ''|*[!0123456789]*) exit 98 ;; esac
    suffix=$(block_suffix)
    [ "$blk" = "block:B$n$suffix" ] || exit 98
    entry="$sd/panes/block%3A%42$n${suffix:+%C3%A9}"
    mode="${STUB_STORE_MODE:-normal}"
    if [ "${STUB_NO_PERSIST:-0}" != 1 ]; then
      if [ "$theme" = default ]; then
        if [ "$mode" != leftover ]; then rm -f "$entry" || exit 98; fi
      elif [ "$mode" != lying ]; then
        mkdir -p "$sd/panes" || exit 98
        case "$mode" in
          wrong) printf 'rex:wrong\n' ;;
          no-newline) printf '%s' "$theme" ;;
          two-newlines) printf '%s\n\n' "$theme" ;;
          *) printf '%s\n' "$theme" ;;
        esac > "$entry" || exit 98
        if [ "$mode" = unreadable ]; then chmod 000 "$entry" || exit 98; fi
      fi
    fi
    if [ "${STUB_DO_HANG:-0}" = 1 ] && [ "$theme" != default ]; then : > "$STUB_STATE/do_hang"; sleep 2; fi
    # An unrelated unreadable entry appears only at Reset, so the final snapshot fails.
    if [ "${STUB_STORE_UNREADABLE:-0}" = 1 ] && [ "$theme" = default ]; then
      mkdir -p "$sd/panes" && : > "$sd/panes/unreadable" && chmod 000 "$sd/panes/unreadable" || exit 98
    fi
    if [ "${STUB_NO_PERSIST:-0}" = 1 ]; then
      printf '{"applied": "%s", "block_id": "%s", "note": "theme not remembered: stub"}\n' "$theme" "$blk"
    elif [ "$theme" = default ]; then
      printf '{"applied": "%s", "block_id": "%s", "forgotten": "%s"}\n' "$theme" "$blk" "$blk"
    else
      printf '{"applied": "%s", "block_id": "%s", "remembered": "%s"}\n' "$theme" "$blk" "$blk"
    fi
    exit 0 ;;
  kill)
    [ "${STUB_KILL_FAIL:-0}" = 1 ] && { echo "stub: kill failed"; exit 1; }
    shift
    for id in "$@"; do grep -v -x -F "$id" "$STUB_STATE/sessions" > "$STUB_STATE/sessions.new"; mv "$STUB_STATE/sessions.new" "$STUB_STATE/sessions"; done
    exit 0 ;;
  ls)
    [ "${STUB_LS_FAIL:-0}" = 1 ] && { echo "stub: ls failed"; exit 1; }
    cat "$STUB_STATE/sessions" 2>/dev/null
    exit 0 ;;
esac
echo "stub rex: refusing subcommand: $*" >&2
exit 97
EOF

cat > "$SANDBOX/bin/launchctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_STATE/launchctl.log"
case "$1" in
  print)
    if [ -f "$STUB_STATE/print.1" ] || [ -n "${STUB_PRINT_HANG_NTH:-}" ]; then
      n=$(cat "$STUB_STATE/print_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/print_n"
      if [ -f "$STUB_STATE/print.1" ]; then
        # A scripted reply is its exit status on the first line, then its stdout.
        { read -r rc && cat; } < "$STUB_STATE/print.$n" || exit 98
        exit "$rc"
      fi
      if [ "${STUB_PRINT_HANG_NTH:-}" = "$n" ]; then
        : > "$STUB_STATE/print_hang"
        i=0; while [ ! -f "$STUB_STATE/print_release" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
      fi
    fi
    [ "${STUB_PRINT_FAULT:-}" = always ] && exit 5
    if [ -f "$STUB_STATE/loaded" ]; then
      if [ -f "$STUB_STATE/draining" ]; then
        n=$(cat "$STUB_STATE/draining")
        if [ "$n" -le 0 ]; then rm -f "$STUB_STATE/loaded" "$STUB_STATE/draining"; exit 113; fi
        echo $((n - 1)) > "$STUB_STATE/draining"
        case "${STUB_PRINT_FAULT:-}" in
          draining) exit 5 ;;
          once-draining) if [ ! -f "$STUB_STATE/print_fault" ]; then : > "$STUB_STATE/print_fault"; exit 5; fi ;;
        esac
      fi
      printf '\tstate = running\n\tpid = 123\n'; exit 0
    fi
    exit 113 ;;
  bootstrap)
    n=$(cat "$STUB_STATE/bootstrap_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/bootstrap_n"
    # What a job started now would run: the module link and init.lua at this moment.
    printf 'link=%s init=%s plist=%s\n' "$(readlink "${STUB_CONF:-/nonexistent}/pane-theme.lua")" \
      "$(md5 -q "${STUB_CONF:-/nonexistent}/init.lua" 2>/dev/null)" "$(md5 -q "$3" 2>/dev/null)" >> "$STUB_STATE/bootstrap_seen"
    if [ "${STUB_BOOTSTRAP_HANG_FIRST:-0}" = 1 ] && [ "$n" = 1 ]; then : > "$STUB_STATE/hanging"; sleep 2; fi
    if [ "${STUB_BOOTSTRAP_FAIL:-0}" = 1 ] || { [ "${STUB_BOOTSTRAP_FAIL_FIRST:-0}" = 1 ] && [ "$n" = 1 ]; }; then
      echo "Bootstrap failed: 5: Input/output error" >&2; exit 5
    fi
    [ "${STUB_BOOTSTRAP_VANISH_NTH:-0}" = "$n" ] && exit 0
    : > "$STUB_STATE/loaded"; exit 0 ;;
  bootout)
    [ -f "$STUB_STATE/loaded" ] || exit 3
    n=$(cat "$STUB_STATE/bootout_n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/bootout_n"
    if [ "${STUB_BOOTOUT_FAIL:-0}" = 1 ]; then echo "Boot-out failed: 5: Input/output error" >&2; exit 5; fi
    if [ "${STUB_BOOTOUT_SLOW:-0}" -gt 0 ]; then echo "$STUB_BOOTOUT_SLOW" > "$STUB_STATE/draining"; else rm -f "$STUB_STATE/loaded"; fi
    # The Nth bootout takes effect, then returns only after a while, so a test can signal the installer meanwhile.
    if [ "${STUB_BOOTOUT_HANG_NTH:-0}" = "$n" ]; then : > "$STUB_STATE/bootout_hang"; sleep 2; fi
    exit "${STUB_BOOTOUT_RC:-0}" ;;
  kickstart)
    [ "${STUB_KICKSTART_FAIL:-0}" = 1 ] && exit 1
    exit 0 ;;
esac
exit 0
EOF

# Every one of these must never be called by the installer; each logs and fails.
cat > "$SANDBOX/bin/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_STATE/curl.log"
exit 22
EOF
cat > "$SANDBOX/bin/pgrep" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_STATE/pgrep.log"
printf '777\n778\n779\n'
EOF
# Holds the installer lock of a home (flock on the folder, read-only) until a release file appears (10 s at most).
cat > "$SANDBOX/bin/holder" <<'EOF'
#!/bin/bash
exec 9< "$1" || exit 90
/usr/bin/lockf -s -t 0 9 || exit 75
: > "$2"
i=0; while [ ! -f "$3" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
EOF
chmod +x "$SANDBOX/bin/rex" "$SANDBOX/bin/launchctl" "$SANDBOX/bin/curl" "$SANDBOX/bin/pgrep" "$SANDBOX/bin/holder" || exit 1

# Every offline check by the real Rex (from a test or through the stand-in) runs with a HOME and a TMPDIR of
# its own inside the sandbox and no XDG_CONFIG_HOME or store override, so Lua that reaches for $HOME never
# reaches the real one.
if [ -n "$REAL_REX" ]; then
  mkdir -p "$SANDBOX/rexhome" "$SANDBOX/rextmp" || exit 1
  {
    printf '#!/bin/bash\n'
    printf 'exec env -u XDG_CONFIG_HOME -u REX_PANE_THEME_STORE HOME=%q TMPDIR=%q %q "$@"\n' "$SANDBOX/rexhome" "$SANDBOX/rextmp" "$REAL_REX"
  } > "$SANDBOX/bin/realrex" && chmod +x "$SANDBOX/bin/realrex" || exit 1
  REAL_REX="$SANDBOX/bin/realrex"
fi

# Stand-in cp, mv and rm, on PATH only for a run with HANG=1. Each runs the real tool; once per
# case, when the tool is STUB_HANG_TOOL and its last argument's name matches the pattern
# STUB_HANG_NAME, it then leaves $STUB_STATE/tool_hang and returns 2 s later, so a test can
# signal the installer right after that side effect took place.
mkdir -p "$SANDBOX/hangbin" || exit 1
cat > "$SANDBOX/hangbin/cp" <<'EOF'
#!/bin/bash
t=$(basename "$0")
# STUB_FAIL_TOOL and STUB_FAIL_NAME: that tool fails, doing nothing, when its last argument's name matches
# (every time, or with STUB_FAIL_NTH only the Nth such call).
if [ "${STUB_FAIL_TOOL:-}" = "$t" ]; then
  for last in "$@"; do :; done
  # shellcheck disable=SC2254  # the pattern is meant to match
  case "$(basename "$last")" in $STUB_FAIL_NAME)
    k=$(cat "$STUB_STATE/fail_n" 2>/dev/null || echo 0); k=$((k + 1)); echo "$k" > "$STUB_STATE/fail_n"
    if [ -z "${STUB_FAIL_NTH:-}" ] || [ "$STUB_FAIL_NTH" = "$k" ]; then echo "$t: $last: stub failure" >&2; exit 1; fi ;;
  esac
fi
# STUB_GROW_NAME, STUB_GROW_FILE, STUB_GROW_KB: once, when cp copies a source of that name, the file grows by
# that many KiB first (a file that grows between the size check and the copy).
if [ -n "${STUB_GROW_NAME:-}" ] && [ "$t" = cp ] && [ ! -f "$STUB_STATE/grown" ]; then
  for a in "$@"; do case "$a" in -*) ;; *) src="$a"; break ;; esac; done
  if [ "$(basename "${src:-}")" = "$STUB_GROW_NAME" ]; then
    : > "$STUB_STATE/grown"
    dd if=/dev/zero bs=1024 count="$STUB_GROW_KB" 2>/dev/null >> "$STUB_GROW_FILE"
  fi
fi
"/bin/$t" "$@"; rc=$?
# With STUB_HANG_NTH, only the Nth matching call hangs.
if [ "${STUB_HANG_TOOL:-}" = "$t" ] && [ ! -f "$STUB_STATE/tool_hang" ]; then
  for last in "$@"; do :; done
  # shellcheck disable=SC2254  # the pattern is meant to match
  case "$(basename "$last")" in $STUB_HANG_NAME)
    k=$(cat "$STUB_STATE/hang_n" 2>/dev/null || echo 0); k=$((k + 1)); echo "$k" > "$STUB_STATE/hang_n"
    if [ "${STUB_HANG_NTH:-1}" = "$k" ]; then : > "$STUB_STATE/tool_hang"; sleep 2; fi ;;
  esac
fi
exit "$rc"
EOF
chmod +x "$SANDBOX/hangbin/cp" || exit 1
# Stand-in stat (HANG=1 runs only): STUB_STAT_FAIL=source fails a stat of the live files, =copy a stat of a
# staged copy (a path with /rex-kit-stage- in it).
cat > "$SANDBOX/hangbin/stat" <<'EOF'
#!/bin/bash
staged=0; post=0
for a in "$@"; do
  case "$a" in */rex-kit-stage-*/post/*) staged=1; post=1 ;; */rex-kit-stage-*) staged=1 ;; esac
done
case "${STUB_STAT_FAIL:-}:$staged:$post" in source:0:*|copy:1:*|post:1:1) echo "stat: stub failure" >&2; exit 1 ;; esac
exec /usr/bin/stat "$@"
EOF
cat > "$SANDBOX/hangbin/grep" <<'EOF'
#!/bin/bash
for arg in "$@"; do
  case "${STUB_REF_SCAN:-}:$arg" in
    init:*/init.cand|helper:./lazy.lua) exit 2 ;;
    partial:./lazy.lua) printf '%s\n' "$arg"; exit 2 ;;
  esac
done
exec /usr/bin/grep "$@"
EOF
cat > "$SANDBOX/hangbin/find" <<'EOF'
#!/bin/bash
if [ "${STUB_REF_SCAN:-}" = enumeration ] && [ "$1" = . ] && [ "$*" != "${*#*-iname}" ]; then exit 1; fi
exec /usr/bin/find "$@"
EOF
chmod +x "$SANDBOX/hangbin/stat" "$SANDBOX/hangbin/grep" "$SANDBOX/hangbin/find" || exit 1
ln -s cp "$SANDBOX/hangbin/mv" && ln -s cp "$SANDBOX/hangbin/rm" || exit 1

# --- helpers ------------------------------------------------------------------
CASE_N=0
H=""        # the sandboxed home of the current case
STATE=""    # the stand-ins' state folder of the current case
RC=0
BGPID=""

# begin_case <home-folder-name> <description>: a fresh home and fresh stand-in state.
begin_case() {
  CASE_N=$((CASE_N + 1))
  H="$SANDBOX/case$CASE_N/${1:-home}"
  STATE="$SANDBOX/case$CASE_N/state"
  mkdir -p "$H" "$STATE" || exit 1
  : > "$STATE/rex.log"
  : > "$STATE/launchctl.log"
  printf '\ncase %s: %s\n' "$CASE_N" "$2"
}

# run_env <NAME=value words> <installer args...>: one run with the stand-ins. With TRACE=1 the installer runs
# under bash -x (PS4 "+"), so its out file also holds the shell's trace of its own variables and calls:
# rollback_ran and rollback_incomplete read the installer's state from it, not its messages.
run_env() {
  local extra="$1"; shift
  # shellcheck disable=SC2086  # $extra is a list of NAME=value words on purpose
  run_with_env $extra "$@"
}
# Quoted NAME=value arguments let a fixture's override contain spaces.
run_with_env() {
  local vars=()
  while [ "$#" -gt 0 ]; do
    case "$1" in *=*) vars+=("$1"); shift ;; *) break ;; esac
  done
  env -u REX_CONFIG -u XDG_CONFIG_HOME -u REX_PANE_THEME_STORE \
    REX_KIT_HOME="$H" REX_BIN="$SANDBOX/bin/rex" REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" \
    REX_KIT_UID=501 STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" STUB_REAL_REX="$REAL_REX" \
    STUB_CONF="$H/.config/rex" STUB_CONFIG_PATH="$H/.config/rex/init.lua" TMPDIR="$SANDBOX" PS4=+ \
    PATH="${HANG:+$SANDBOX/hangbin:}$SANDBOX/bin:$PATH" "${vars[@]+${vars[@]}}" ${TRACE:+/bin/bash -x} "$INSTALL" "$@" > "$STATE/out" 2>&1 &
  BGPID=$!
  if [ "${BG:-0}" = 1 ]; then return 0; fi
  wait "$BGPID"
  RC=$?
}
run_install() { run_env "" "$@"; }
run_install_env() { run_env "$@"; }
# After a TRACE=1 run: whether the rollback ran, and whether it set ROLLBACK_BAD (the rollback is incomplete).
rollback_ran() { grep -q -x -F '+rollback' "$STATE/out"; }
rollback_incomplete() { grep -q -x -F '+ROLLBACK_BAD=1' "$STATE/out"; }

snap() { find "$1" -exec stat -f '%N|%z|%m|%Sp|%Y' {} \; 2>/dev/null | LC_ALL=C sort; }
count_in() { grep -c -E -e "$1" "$2" 2>/dev/null; }
plist_of() { printf '%s' "$H/Library/LaunchAgents/local.rex.pane-theme-watch.plist"; }
conf_of() { printf '%s' "$H/.config/rex"; }
init_of() { printf '%s' "$H/.config/rex/init.lua"; }
backups() { find "$(conf_of)" -maxdepth 1 -name "$1.bak-*" 2>/dev/null | wc -l | tr -d ' '; }
inode_of() { stat -f %i "$1"; }
mode_of() { stat -f %Lp "$1"; }
log_calls() { grep -c -E -e "$1" "$STATE/launchctl.log" 2>/dev/null || true; }
lock_free() { /bin/bash -c 'exec 9< "$1" && /usr/bin/lockf -s -t 0 9' sh "$H"; }
# signal_at <state file>: waits (bounded) until a stand-in leaves that file, then sends TERM to
# the background run and waits for it; sets RC.
signal_at() {
  local n=0
  while [ ! -f "$STATE/$1" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  check "the run reached the point where the signal is sent ($1)" test -f "$STATE/$1"
  kill -TERM "$BGPID"
  wait "$BGPID"
  RC=$?
}

BEGIN_LINE='-- rex-kit:begin pane-theme (managed by rex-kit install.sh; keep these 3 lines together)'
# The managed line loads the module under pcall, so a module that fails to load does not take the rest
# of init.lua with it; do ... end keeps its locals out of the owner's code.
SETUP_LINE='do local ok, pt = pcall(require, "pane-theme") if ok then pt.setup{} end end'
# The line of the first version: the middle of an older stanza, or a bare line.
LEGACY_LINE='require("pane-theme").setup{}'
END_LINE='-- rex-kit:end pane-theme'
STANZA="$BEGIN_LINE
$SETUP_LINE
$END_LINE"
OLD_STANZA="$BEGIN_LINE
$LEGACY_LINE
$END_LINE"

# A stand-in for rex-workspaces, so an init.lua that requires it loads under the real Rex.
fake_rexws() {
  mkdir -p "$(conf_of)/rex-workspaces"
  cat > "$(conf_of)/rex-workspaces/init.lua" <<'LUA'
local M = {}
function M.setup()
  for i = 1, 6 do
    rex.action{ name = "ws_" .. i, title = "WS " .. i, run = function() end }
  end
end
return M
LUA
}

# The pane-theme action names the installed config registers, sorted, from the real Rex.
installed_names() {
  env REX_CONFIG="$(init_of)" "$REAL_REX" --autostart=false config check --json 2>/dev/null \
    | LC_ALL=C sed -n -E 's/^      "name": "(pane_theme[a-z_]*|session_theme)",$/\1/p' | LC_ALL=C sort | tr '\n' ' '
}
ALL_NAMES="pane_theme pane_theme_favorite pane_theme_unfavorite pane_theme_watch_restart session_theme "

# An old-style install: the bare setup line, a link elsewhere, a different plist, job loaded.
seed_old_install() {
  mkdir -p "$(conf_of)" "$H/Library/LaunchAgents"
  fake_rexws
  printf 'require("rex-workspaces").setup{}\nrequire("pane-theme").setup{}\n' > "$(conf_of)/init.lua"
  chmod 600 "$(conf_of)/init.lua"
  ln -s /somewhere/else/pane-theme.lua "$(conf_of)/pane-theme.lua"
  cat > "$(plist_of)" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>local.rex.pane-theme-watch</string></dict></plist>
PL
  : > "$STATE/loaded"
  cp "$(conf_of)/init.lua" "$STATE/init.orig"
  cp "$(plist_of)" "$STATE/plist.orig"
}
# After a failed, rolled-back run the seeded state must be back.
assert_seed_restored() {
  check "init.lua is byte-identical again" cmp -s "$(conf_of)/init.lua" "$STATE/init.orig"
  equal "init.lua mode kept" "$(mode_of "$(conf_of)/init.lua")" "600"
  equal "module link points where it did" "$(readlink "$(conf_of)/pane-theme.lua")" "/somewhere/else/pane-theme.lua"
  check "plist is byte-identical again" cmp -s "$(plist_of)" "$STATE/plist.orig"
  check "the old job is loaded again" test -f "$STATE/loaded"
  equal "no backups left behind" "$(find "$H" -name '*.bak-*' | wc -l | tr -d ' ')" "0"
  equal "no temp files left behind" "$(find "$H" -name '*tmp*' -o -name '*.new-*' | wc -l | tr -d ' ')" "0"
  check "another installer can acquire the lock" lock_free
  # When the old job was started again, it started on the old module link and the old init.lua.
  if [ -f "$STATE/bootstrap_seen" ] && [ "$(wc -l < "$STATE/bootstrap_seen" | tr -d ' ')" -ge 2 ]; then
    case "$(tail -n 1 "$STATE/bootstrap_seen")" in
      "link=/somewhere/else/pane-theme.lua init=$(md5 -q "$STATE/init.orig") "*) pass ;;
      *) fail "the old job was started before its files were restored: $(tail -n 1 "$STATE/bootstrap_seen")" ;;
    esac
  fi
}

echo "install.sh sandbox tests (sandbox: $SANDBOX)"
REFUSAL_MESSAGE='The installer did not apply the plan.'

# --- 1. fresh install ---------------------------------------------------------
begin_case home "fresh install"
run_install
equal "fresh install exits 0" "$RC" "0"
equal "module link target" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
equal "init.lua is exactly the managed stanza" "$(cat "$(init_of)")" "$STANZA"
check "plist exists" test -f "$(plist_of)"
check "plist lints" plutil -lint "$(plist_of)"
check_not "plist has no @TOKEN@ left" env LC_ALL=C grep -q '@[A-Z_]*@' "$(plist_of)"
equal "plist label" "$(plutil -extract Label raw -o - "$(plist_of)")" "local.rex.pane-theme-watch"
equal "plist rex path" "$(plutil -extract ProgramArguments.0 raw -o - "$(plist_of)")" "$SANDBOX/bin/rex"
equal "plist log path" "$(plutil -extract StandardOutPath raw -o - "$(plist_of)")" "$H/Library/Logs/rex-pane-theme-watch.log"
check "launchctl bootstrap called for the plist" grep -q -F -x "bootstrap gui/501 $(plist_of)" "$STATE/launchctl.log"
check "config check ran" grep -q -F "config check" "$STATE/rex.log"
check_not "no reload without a server" grep -q -F "config reload" "$STATE/rex.log"
check "final line has the module md5" grep -q "$MODULE_MD5" "$STATE/out"
equal "no backups on a fresh install" "$(find "$(conf_of)" -name '*.bak-*' | wc -l | tr -d ' ')" "0"
check_not "rex-workspaces never fetched" test -s "$STATE/curl.log"
check "another installer can acquire the lock" lock_free

# --- 2. re-run is a no-op -------------------------------------------------------
begin_case home "re-run is a no-op"
run_install
before=$(snap "$H")
: > "$STATE/launchctl.log"
: > "$STATE/rex.log"
run_install
equal "re-run exits 0" "$RC" "0"
equal "re-run changes no file" "$(snap "$H")" "$before"
equal "re-run keeps one stanza" "$(count_in '^-- rex-kit:begin pane-theme' "$(init_of)")" "1"
check_not "re-run does not bootout" grep -q '^bootout' "$STATE/launchctl.log"
check_not "re-run does not bootstrap" grep -q '^bootstrap' "$STATE/launchctl.log"
check "re-run restarts the watcher" grep -q "^kickstart -k gui/501/local.rex.pane-theme-watch" "$STATE/launchctl.log"
equal "re-run adds no backups" "$(find "$(conf_of)" "$H/Library" -name '*.bak-*' | wc -l | tr -d ' ')" "0"

# --- 3. an existing regular module file is backed up, then linked ----------------
begin_case home "existing module file"
mkdir -p "$(conf_of)"
printf 'old module body\n' > "$(conf_of)/pane-theme.lua"
run_install
equal "exits 0" "$RC" "0"
check "now a link into the repo" test "$(readlink "$(conf_of)/pane-theme.lua")" = "$MODULE"
equal "one module backup" "$(backups pane-theme.lua)" "1"
equal "backup keeps the old body" "$(cat "$(conf_of)"/pane-theme.lua.bak-*)" "old module body"

# --- 3b. a link elsewhere is replaced and its old target is printed ---------------
begin_case home "link elsewhere"
mkdir -p "$(conf_of)"
ln -s "/somewhere/else/pane-theme.lua" "$(conf_of)/pane-theme.lua"
run_install
equal "exits 0" "$RC" "0"
equal "link now points into the repo" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "old target printed" grep -q -F "/somewhere/else/pane-theme.lua" "$STATE/out"

# --- 4. init.lua rewrites are atomic and keep the mode --------------------
begin_case home "init.lua gets the stanza without a trailing newline in the original"
mkdir -p "$(conf_of)"
fake_rexws
printf 'require("rex-workspaces").setup{}' > "$(init_of)"   # no trailing newline
chmod 600 "$(init_of)"
ino=$(inode_of "$(init_of)")
run_install
equal "exits 0" "$RC" "0"
equal "init.lua content" "$(cat "$(init_of)")" "require(\"rex-workspaces\").setup{}
$STANZA"
equal "one init.lua backup" "$(backups init.lua)" "1"
equal "backup is the old file" "$(cat "$(conf_of)"/init.lua.bak-*)" 'require("rex-workspaces").setup{}'
check "init.lua was replaced by a rename, not truncated in place" test "$(inode_of "$(init_of)")" != "$ino"
equal "init.lua keeps its mode" "$(mode_of "$(init_of)")" "600"

# --- 4b. a failing staged check changes nothing at all ---------------------
begin_case home "staged config check fails"
mkdir -p "$(conf_of)"
fake_rexws
printf 'require("rex-workspaces").setup{}\n' > "$(init_of)"
sleep 1
before=$(snap "$H")
run_install_env "STUB_CHECK_FAIL=1 STUB_SERVER_UP=1"
equal "exits 1" "$RC" "1"
check "failure output shown" grep -q -F "syntax error" "$STATE/out"
check "says the installer did not apply the plan" grep -q -F "$REFUSAL_MESSAGE" "$STATE/out"
equal "home is byte-for-byte as it was" "$(snap "$H")" "$before"
check_not "no launchctl bootout/bootstrap/kickstart" grep -q -E '^(bootout|bootstrap|kickstart)' "$STATE/launchctl.log"
check_not "config reload never called" grep -q -F "config reload" "$STATE/rex.log"

# --- 4c. a valid config that the appended stanza would break is refused untouched ------
begin_case home "init.lua ends with a return"
if need_real "init.lua ending in return"; then
  mkdir -p "$(conf_of)"
  printf 'rex.log("hi")\nreturn {}\n' > "$(init_of)"
  sleep 1
  before=$(snap "$H")
  run_install
  equal "exits 1" "$RC" "1"
  check "says the installer did not apply the plan" grep -q -F "$REFUSAL_MESSAGE" "$STATE/out"
  equal "home is byte-for-byte as it was" "$(snap "$H")" "$before"
  check_not "no launchctl bootstrap" grep -q '^bootstrap' "$STATE/launchctl.log"
fi

# --- 4d. a failing check after the change rolls everything back ---------------
begin_case home "live check fails after the change: rollback"
seed_old_install
run_install_env "STUB_CHECK_FAIL_NTH=2"
equal "exits 1" "$RC" "1"
assert_seed_restored

begin_case home "reload fails: rollback and reload of the restored config"
seed_old_install
run_install_env "STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1"
equal "exits 1" "$RC" "1"
equal "reload tried again for the restored config" "$(count_in 'config reload' "$STATE/rex.log")" "2"
assert_seed_restored

# --- 4e. a rejected bootstrap restores the previous plist and job -----------------
begin_case home "bootstrap fails once: previous plist and job restored"
seed_old_install
run_install_env "STUB_BOOTSTRAP_FAIL_FIRST=1"
equal "exits 1" "$RC" "1"
check "shows launchctl's message" grep -q -F "Input/output error" "$STATE/out"
assert_seed_restored

begin_case home "bootstrap fails on a fresh machine: nothing is left"
run_install_env "STUB_BOOTSTRAP_FAIL=1"
equal "exits 1" "$RC" "1"
check_not "no plist left" test -e "$(plist_of)"
check_not "no init.lua left" test -e "$(init_of)"
check_not "no module link left" test -L "$(conf_of)/pane-theme.lua"
equal "no temp files left behind" "$(find "$H" -name '*tmp*' -o -name '*.new-*' | wc -l | tr -d ' ')" "0"

# --- 4e2. the staged config leaves out the store, old and new (0.10.0) ---------------------
begin_case home "staged config leaves out the store"
mkdir -p "$(conf_of)/pane-themes.d/panes" "$(conf_of)/pane-themes.d.migrating-1.2.3"
printf '{}' > "$(conf_of)/pane-themes.json"
printf '{}' > "$(conf_of)/workspaces.json"
run_install
equal "install exits 0" "$RC" "0"
check "a staged config folder was checked" test -s "$STATE/staged.ls"
check "other config files are staged" grep -q -x -F "workspaces.json" "$STATE/staged.ls"
check_not "no store file or folder is staged" grep -q -E '^pane-themes' "$STATE/staged.ls"
check_not "the installer lock is not staged" grep -q -F "rex-kit-install.lock" "$STATE/staged.ls"

# --- 4f. a failed bootout is not ignored ---------------------------------------------
begin_case home "bootout fails on install"
seed_old_install
run_install_env "STUB_BOOTOUT_FAIL=1"
equal "exits 1" "$RC" "1"
check "reports the bootout failure" grep -q -F "bootout failed" "$STATE/out"
assert_seed_restored
equal "no bootstrap was attempted" "$(log_calls '^bootstrap')" "0"

begin_case home "bootout is slow: bootstrap waits until the job is gone"
seed_old_install
run_install_env "STUB_BOOTOUT_SLOW=3"
equal "exits 0" "$RC" "0"
bo=$(grep -n '^bootout' "$STATE/launchctl.log" | head -n 1 | cut -d: -f1)
bs=$(grep -n '^bootstrap' "$STATE/launchctl.log" | head -n 1 | cut -d: -f1)
prints=$(sed -n "$((bo + 1)),$((bs - 1))p" "$STATE/launchctl.log" | grep -c '^print')
check "at least three print polls sit between bootout and bootstrap" test "$prints" -ge 3
check "new plist is in place" grep -q -F "<integer>10</integer>" "$(plist_of)"

begin_case home "bootout never completes: the wait is bounded"
seed_old_install
start=$SECONDS
run_install_env "STUB_BOOTOUT_SLOW=100000 REX_KIT_BOOTOUT_WAIT=1"
equal "exits 1" "$RC" "1"
check "says the job is still loaded" grep -q -F "still loaded" "$STATE/out"
check "gave up within a few seconds" test $((SECONDS - start)) -le 8
equal "no bootstrap was attempted" "$(log_calls '^bootstrap')" "0"

begin_case home "bootout of a job that is not loaded is skipped, not an error"
run_install
rm -f "$STATE/loaded"
sed -i '' 's/<integer>10<\/integer>/<integer>20<\/integer>/' "$(plist_of)"
: > "$STATE/launchctl.log"
run_install
equal "exits 0" "$RC" "0"
equal "no bootout call for an unloaded job" "$(log_calls '^bootout')" "0"
check "job loaded afterwards" test -f "$STATE/loaded"

# --- 4g. a symlinked plist is refused, not written through -------------------------------
begin_case home "plist is a symlink"
mkdir -p "$H/Library/LaunchAgents" "$H/dotfiles"
printf 'hand-managed plist\n' > "$H/dotfiles/plist"
ln -s "$H/dotfiles/plist" "$(plist_of)"
before=$(snap "$H")
run_install
equal "exits 1" "$RC" "1"
check "says it is a symbolic link and how to resolve it" grep -q -F "symbolic link" "$STATE/out"
equal "target content untouched" "$(cat "$H/dotfiles/plist")" "hand-managed plist"
check "still a symlink" test -L "$(plist_of)"
equal "nothing else changed either" "$(snap "$H")" "$before"
equal "no launchctl mutation" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

begin_case home "plist is replaced, not edited in place"
run_install
ino=$(inode_of "$(plist_of)")
sed -i '' 's/<integer>10<\/integer>/<integer>20<\/integer>/' "$(plist_of)"
ino2=$(inode_of "$(plist_of)")
run_install
equal "exits 0" "$RC" "0"
check "plist content is the template's again" grep -q -F "<integer>10</integer>" "$(plist_of)"
check "the directory entry was replaced by a rename" test "$(inode_of "$(plist_of)")" != "$ino2"
equal "old plist kept as a backup" "$(backups local.rex.pane-theme-watch.plist)" "1"
: "$ino"

# --- 5. a running server gets a reload -----------------------------------------------
begin_case home "server running"
run_install_env "STUB_SERVER_UP=1"
equal "exits 0" "$RC" "0"
check "config reload called" grep -q -F "config reload" "$STATE/rex.log"

# --- 5b. every check names the file it checks -------------------------------------
begin_case home "config checks name their file"
run_install_env "STUB_SERVER_UP=1"
check_not "no check ran without REX_CONFIG" grep -q -E '^check REX_CONFIG=$' "$STATE/rex.log"
check "a check of the staged candidate ran outside the config folder" grep -q -E "^check REX_CONFIG=$SANDBOX/.*stage.*init.lua" "$STATE/rex.log"
# The check after the change runs on a private copy of the installed file, never on the live one.
equal "two staged checks ran (before and after the change)" "$(grep -c -E "^check REX_CONFIG=$SANDBOX/rex-kit-stage-[^/]*/conf/init.lua\$" "$STATE/rex.log")" "2"
check_not "no check ran on the live init.lua" grep -q -F -x "check REX_CONFIG=$(init_of)" "$STATE/rex.log"

begin_case home "REX_CONFIG points elsewhere"
before=$(snap "$H")
run_install_env "REX_CONFIG=$SANDBOX/elsewhere.lua"
equal "exits 1" "$RC" "1"
check "names REX_CONFIG" grep -q -F "REX_CONFIG" "$STATE/out"
equal "nothing changed" "$(snap "$H")" "$before"
run_install_env "XDG_CONFIG_HOME=$SANDBOX/xdg"
equal "XDG_CONFIG_HOME elsewhere: exits 1" "$RC" "1"
check "names XDG_CONFIG_HOME" grep -q -F "XDG_CONFIG_HOME" "$STATE/out"
equal "nothing changed" "$(snap "$H")" "$before"
run_install_env "REX_CONFIG=$(init_of)"
equal "REX_CONFIG equal to the installed file: exits 0" "$RC" "0"

begin_case home "XDG_CONFIG_HOME that matches"
run_install_env "XDG_CONFIG_HOME=$H/.config"
equal "exits 0" "$RC" "0"
run_install_env "XDG_CONFIG_HOME=$H/.config"
run_install uninstall
equal "uninstall exits 0" "$RC" "0"

# --- 6. --dry-run changes nothing -------------------------------------------------------
begin_case home "dry run on an empty home"
before=$(snap "$H")
run_install --dry-run
equal "exits 0" "$RC" "0"
equal "empty home unchanged" "$(snap "$H")" "$before"
check "prints what it would do" grep -q -F "would" "$STATE/out"
check_not "no launchctl bootout/bootstrap/kickstart" grep -q -E '^(bootout|bootstrap|kickstart)' "$STATE/launchctl.log"

begin_case home "dry run on a seeded home"
mkdir -p "$(conf_of)" "$H/Library/LaunchAgents"
printf 'old module body\n' > "$(conf_of)/pane-theme.lua"
fake_rexws
printf 'require("rex-workspaces").setup{}\n' > "$(conf_of)/init.lua"
printf '<plist/>\n' > "$(plist_of)"
sleep 1
before=$(snap "$H")
run_install_env "STUB_SERVER_UP=1" --dry-run
equal "exits 0" "$RC" "0"
equal "seeded home unchanged (names, sizes, mtimes)" "$(snap "$H")" "$before"
check_not "no launchctl bootout/bootstrap/kickstart" grep -q -E '^(bootout|bootstrap|kickstart)' "$STATE/launchctl.log"
check_not "no config reload" grep -q -F "config reload" "$STATE/rex.log"

# --- 7. uninstall ------------------------------------------------------------------------
begin_case home "uninstall"
mkdir -p "$(conf_of)"
fake_rexws
printf 'require("rex-workspaces").setup{}\n' > "$(init_of)"
run_install
printf '{"favorites":["rex:dracula"],"panes":{"b1":"default"}}' > "$(conf_of)/pane-themes.json"
cp "$(conf_of)/pane-themes.json" "$STATE/store.orig"
mkdir -p "$(conf_of)/pane-themes.d/panes" "$(conf_of)/pane-themes.d/favorites"
printf 'rex:dracula\n' > "$(conf_of)/pane-themes.d/panes/b1"
printf '1797000000\n' > "$(conf_of)/pane-themes.d/favorites/rex%3Adracula"
store_dir_before=$(snap "$(conf_of)/pane-themes.d")
printf 'older module\n' > "$(conf_of)/pane-theme.lua.bak-20200101-000000"
: > "$STATE/launchctl.log"
ino=$(inode_of "$(init_of)")
chmod 600 "$(init_of)"
run_install_env "STUB_SERVER_UP=1" uninstall
equal "uninstall exits 0" "$RC" "0"
check_not "module link removed" test -e "$(conf_of)/pane-theme.lua"
check_not "module link removed (not even dangling)" test -L "$(conf_of)/pane-theme.lua"
check_not "stanza removed" grep -q 'pane-theme' "$(init_of)"
equal "other init.lua lines kept" "$(cat "$(init_of)")" 'require("rex-workspaces").setup{}'
check "init.lua was replaced by a rename, not truncated in place" test "$(inode_of "$(init_of)")" != "$ino"
equal "init.lua keeps its mode" "$(mode_of "$(init_of)")" "600"
check_not "plist removed" test -e "$(plist_of)"
equal "plist kept as a backup outside LaunchAgents" "$(backups local.rex.pane-theme-watch.plist)" "1"
equal "no backup left inside LaunchAgents" "$(find "$H/Library/LaunchAgents" -name '*.bak-*' | wc -l | tr -d ' ')" "0"
check "watcher booted out" grep -q '^bootout gui/501/local.rex.pane-theme-watch' "$STATE/launchctl.log"
check "config reloaded" grep -q -F "config reload" "$STATE/rex.log"
check "pane-themes.json byte-identical" cmp -s "$(conf_of)/pane-themes.json" "$STATE/store.orig"
equal "pane-themes.d unchanged" "$(snap "$(conf_of)/pane-themes.d")" "$store_dir_before"
check "the summary names the store folder" grep -q -F "pane-themes.d" "$STATE/out"
check "older module backup kept" test -f "$(conf_of)/pane-theme.lua.bak-20200101-000000"
check "init.lua backup made" test "$(backups init.lua)" -ge 1
check "summary names every kind of backup it leaves" grep -q -F '*.bak-*' "$STATE/out"

# --- 7b. a failed bootout on uninstall is reported and changes nothing ---------------------
begin_case home "uninstall with a failing bootout"
run_install
before=$(snap "$H")
run_install_env "STUB_BOOTOUT_FAIL=1" uninstall
equal "exits 1" "$RC" "1"
check "reports the bootout failure" grep -q -F "bootout failed" "$STATE/out"
check_not "does not claim the watcher stopped" grep -q -F "watcher stopped" "$STATE/out"
equal "nothing changed" "$(snap "$H")" "$before"

# --- 8. uninstall leaves a module that is not ours alone --------------------------------
begin_case home "uninstall with a foreign module file"
mkdir -p "$(conf_of)"
printf 'my own module\n' > "$(conf_of)/pane-theme.lua"
printf '%s\n' "$LEGACY_LINE" > "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "regular file kept" "$(cat "$(conf_of)/pane-theme.lua")" "my own module"
check "says it was left" grep -q -F "left as is" "$STATE/out"

begin_case home "uninstall with a link elsewhere"
mkdir -p "$(conf_of)"
ln -s "/somewhere/else/pane-theme.lua" "$(conf_of)/pane-theme.lua"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "foreign link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "/somewhere/else/pane-theme.lua"

# --- 8b. uninstall keeps a reference it does not own, and its module ---------------------
begin_case home "uninstall with a hand-written reference"
run_install
printf 'local pt = require("pane-theme")\npt.setup{}\n' >> "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
check "link kept while init.lua still loads it" test -L "$(conf_of)/pane-theme.lua"
check "line left for the owner" grep -q 'local pt = require("pane-theme")' "$(init_of)"
check_not "own stanza is gone" grep -q 'rex-kit:begin' "$(init_of)"
check "says another reference remains" grep -q -F "another reference" "$STATE/out"

# --- 8c. uninstall --dry-run changes nothing ---------------------------------------------------
begin_case home "uninstall dry run"
run_install
before=$(snap "$H")
: > "$STATE/launchctl.log"
run_install_env "STUB_SERVER_UP=1" uninstall --dry-run
equal "exits 0" "$RC" "0"
equal "nothing changed" "$(snap "$H")" "$before"
check_not "no bootout" grep -q '^bootout' "$STATE/launchctl.log"

# --- 8d. uninstall removes only its own stanza -----------------------------------------------
begin_case home "uninstall: stanza between other lines"
mkdir -p "$(conf_of)"
fake_rexws
printf 'require("rex-workspaces").setup{}\n%s\nrex.bind("x", "y")\n' "$STANZA" > "$(init_of)"
ln -s "$MODULE" "$(conf_of)/pane-theme.lua"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "only the stanza is gone" "$(cat "$(init_of)")" 'require("rex-workspaces").setup{}
rex.bind("x", "y")'
check_not "link removed" test -L "$(conf_of)/pane-theme.lua"

begin_case home "uninstall: an edited stanza is not ours to remove"
mkdir -p "$(conf_of)"
printf '%s\nrequire("pane-theme").setup{ theme = "x" }\n%s\n' "$BEGIN_LINE" "$END_LINE" > "$(init_of)"
cp "$(init_of)" "$STATE/init.orig"
ln -s "$MODULE" "$(conf_of)/pane-theme.lua"
run_install uninstall
equal "exits 0" "$RC" "0"
check "init.lua untouched" cmp -s "$(init_of)" "$STATE/init.orig"
check "module link kept" test -L "$(conf_of)/pane-theme.lua"
check "says to remove it by hand" grep -q -F "by hand" "$STATE/out"

# --- 8e. migration: the line the previous version added -----------------------------------------
begin_case home "legacy line is converted into the stanza"
mkdir -p "$(conf_of)"
fake_rexws
printf 'require("rex-workspaces").setup{}\nrequire("pane-theme").setup{}   \nrex.bind("x", "y")\n' > "$(init_of)"
run_install
equal "exits 0" "$RC" "0"
equal "the legacy line became the stanza, in place" "$(cat "$(init_of)")" "require(\"rex-workspaces\").setup{}
$STANZA
rex.bind(\"x\", \"y\")"
equal "exactly one setup line" "$(count_in 'pcall\(require, "pane-theme"\)' "$(init_of)")" "1"
equal "no bare setup line left" "$(count_in 'require\("pane-theme"\)\.setup' "$(init_of)")" "0"
equal "init.lua backed up" "$(backups init.lua)" "1"
run_install
check "second run changes nothing" test "$(count_in 'rex-kit:begin' "$(init_of)")" = 1

begin_case home "uninstall removes the legacy line"
mkdir -p "$(conf_of)"
fake_rexws
printf 'require("rex-workspaces").setup{}\nrequire("pane-theme").setup{}\n' > "$(init_of)"
ln -s "$MODULE" "$(conf_of)/pane-theme.lua"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "legacy line removed" "$(cat "$(init_of)")" 'require("rex-workspaces").setup{}'
check_not "link removed" test -L "$(conf_of)/pane-theme.lua"

begin_case home "a damaged stanza is refused"
mkdir -p "$(conf_of)"
printf '%s\nrequire("pane-theme").setup{ x = 1 }\n%s\n' "$BEGIN_LINE" "$END_LINE" > "$(init_of)"
before=$(snap "$H")
run_install
equal "exits 1" "$RC" "1"
check "says the stanza was edited" grep -q -F "edited" "$STATE/out"
equal "nothing changed" "$(snap "$H")" "$before"

# --- 8f. require variants: detection is by what the config registers ------------------
# variant <description> <init.lua text> <expected: append|keep>
variant() {
  begin_case home "require variant: $1"
  mkdir -p "$(conf_of)"
  fake_rexws
  printf 'require("rex-workspaces").setup{}\n%s\n' "$2" > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  run_install
  equal "exits 0" "$RC" "0"
  case "$3" in
    append)
      equal "stanza added once" "$(count_in '^-- rex-kit:begin pane-theme' "$(init_of)")" "1"
      equal "original text kept above the stanza" "$(head -n "$(wc -l < "$STATE/init.orig" | tr -d ' ')" "$(init_of)")" "$(cat "$STATE/init.orig")" ;;
    keep)
      check "init.lua left byte-identical" cmp -s "$(init_of)" "$STATE/init.orig"
      check "says the reference is not managed" grep -q -F "not managed" "$STATE/out" ;;
  esac
  if [ -n "$REAL_REX" ]; then
    equal "the installed config registers the five pane-theme actions" "$(installed_names)" "$ALL_NAMES"
  fi
}
if need_real "require variants"; then
  variant "bare require, no setup" 'require("pane-theme")' append
  variant "commented setup line" '-- require("pane-theme").setup{}' append
  variant "setup inside a block comment" '--[[
require("pane-theme").setup{}
]]' append
  variant "inline comment only" 'x = 1 -- require("pane-theme").setup{}' append
  variant "spaces inside require" 'require ( "pane-theme" ).setup{}' keep
  variant "local alias and a later setup" 'local pt = require ("pane-theme")
pt.setup{}' keep
  variant "single quotes" "require('pane-theme').setup{}" keep
  variant "paren-free call" 'require "pane-theme".setup{}' keep
fi

begin_case home "uninstall keeps the module for a reference it does not own"
if need_real "alias reference"; then
  mkdir -p "$(conf_of)"
  printf 'local pt = require ("pane-theme")\npt.setup{}\n' > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  run_install
  run_install uninstall
  equal "exits 0" "$RC" "0"
  check "init.lua untouched" cmp -s "$(init_of)" "$STATE/init.orig"
  check "module link kept" test -L "$(conf_of)/pane-theme.lua"
  check "says another reference remains" grep -q -F "another reference" "$STATE/out"
fi

# --- 9. odd home paths still give a valid plist ---------------------------------------
begin_case "odd home & co" "home path with a space and an ampersand"
run_install
equal "exits 0" "$RC" "0"
check "plist lints" plutil -lint "$(plist_of)"
check "ampersand is escaped in the XML" grep -q -F "odd home &amp; co" "$(plist_of)"
equal "log path decodes to the real path" "$(plutil -extract StandardOutPath raw -o - "$(plist_of)")" "$H/Library/Logs/rex-pane-theme-watch.log"
equal "Lua package.path line decodes to the real path" "$(plutil -extract ProgramArguments.5 raw -o - "$(plist_of)")" "package.path = \"$H/.config/rex/?.lua;\" .. package.path; require('pane-theme').watch()"

begin_case 'q"b\c home' "home path with a double quote and a backslash"
run_install
equal "exits 0" "$RC" "0"
check "plist lints" plutil -lint "$(plist_of)"
equal "log path decodes to the real path" "$(plutil -extract StandardOutPath raw -o - "$(plist_of)")" "$H/Library/Logs/rex-pane-theme-watch.log"
code=$(plutil -extract ProgramArguments.5 raw -o - "$(plist_of)")
check_not "the command is not the unescaped path" test "$code" = "package.path = \"$H/.config/rex/?.lua;\" .. package.path; require('pane-theme').watch()"
if need_real "Lua string of a home with quote and backslash"; then
  # The watcher command, with the watch() call replaced by an assertion on package.path.
  chunk=${code%require\(\'pane-theme\'\).watch\(\)}
  mkdir -p "$SANDBOX/case$CASE_N/luacheck"
  printf '%sassert(package.path:sub(1, #[[%s]]) == [[%s]])\n' "$chunk" "$H/.config/rex/?.lua;" "$H/.config/rex/?.lua;" > "$SANDBOX/case$CASE_N/luacheck/init.lua"
  out=$(env REX_CONFIG="$SANDBOX/case$CASE_N/luacheck/init.lua" "$REAL_REX" --autostart=false config check 2>&1)
  equal "the watcher's Lua loads and sees the real path" "$?" "0"
  check_not "no Lua error reported" grep -q -E 'syntax error|failed before it finished' <<<"$out"
fi

# --- 10. finding rex -------------------------------------------------------------------------------
begin_case home "REX_BIN set but not executable"
env TMPDIR="$SANDBOX" REX_KIT_HOME="$H" REX_BIN="$SANDBOX/no-such-rex" REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" STUB_STATE="$STATE" "$INSTALL" > "$STATE/out" 2>&1
equal "exits 1" "$?" "1"
check "names the problem" grep -q -F "REX_BIN" "$STATE/out"
equal "nothing was created" "$(find "$H" | wc -l | tr -d ' ')" "1"

begin_case home "rex found on PATH, then in the home Applications folder"
mkdir -p "$SANDBOX/case$CASE_N/pathbin" "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS"
cp "$SANDBOX/bin/rex" "$SANDBOX/case$CASE_N/pathbin/rex"
cp "$SANDBOX/bin/rex" "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
env -u REX_BIN -u REX_CONFIG -u XDG_CONFIG_HOME TMPDIR="$SANDBOX" HOME="$H" REX_KIT_HOME="$H" REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" REX_KIT_UID=501 \
  STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" PATH="$SANDBOX/case$CASE_N/pathbin:$PATH" "$INSTALL" > "$STATE/out" 2>&1
equal "PATH install exits 0" "$?" "0"
equal "PATH rex wins" "$(plutil -extract ProgramArguments.0 raw -o - "$(plist_of)")" "$SANDBOX/case$CASE_N/pathbin/rex"
begin_case home "rex only in the home Applications folder"
mkdir -p "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS"
cp "$SANDBOX/bin/rex" "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
env -u REX_BIN -u REX_CONFIG -u XDG_CONFIG_HOME TMPDIR="$SANDBOX" HOME="$H" REX_KIT_HOME="$H" REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" REX_KIT_UID=501 \
  STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" PATH="/usr/bin:/bin" "$INSTALL" > "$STATE/out" 2>&1
equal "Applications install exits 0" "$?" "0"
equal "Applications rex used" "$(plutil -extract ProgramArguments.0 raw -o - "$(plist_of)")" "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"

# find_rex looks under REX_KIT_HOME, not under the caller's HOME
begin_case home "rex in REX_KIT_HOME while HOME is another folder"
mkdir -p "$SANDBOX/case$CASE_N/otherhome" "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS"
cp "$SANDBOX/bin/rex" "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
env -u REX_BIN -u REX_CONFIG -u XDG_CONFIG_HOME TMPDIR="$SANDBOX" HOME="$SANDBOX/case$CASE_N/otherhome" REX_KIT_HOME="$H" REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" REX_KIT_UID=501 \
  STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" PATH="/usr/bin:/bin" "$INSTALL" > "$STATE/out" 2>&1
equal "exits 0" "$?" "0"
equal "the rex under REX_KIT_HOME is used" "$(plutil -extract ProgramArguments.0 raw -o - "$(plist_of)")" "$H/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"

# --- 11. status ----------------------------------------------------------------------------------------
begin_case home "status"
run_install
mkdir -p "$(conf_of)/pane-themes.d/sessions" "$(conf_of)/pane-themes.d/favorites" "$(conf_of)/pane-themes.d/.tmp"
printf 'rex:t1\n' > "$(conf_of)/pane-themes.d/sessions/SECRET-LABEL-SENTINEL"
printf '1797000000\n' > "$(conf_of)/pane-themes.d/favorites/SECRET-THEME-SENTINEL"
printf 'x\n' > "$(conf_of)/pane-themes.d/.tmp/leftover"
printf 'inst\n' > "$(conf_of)/pane-themes.d/server-instance"
snapshot_before=$(snap "$H")
run_install status
equal "status exits 0" "$RC" "0"
check "reports the link into this checkout" grep -q -F "this checkout" "$STATE/out"
check "reports the plist matches" grep -q -F "matches the template" "$STATE/out"
check "reports the managed stanza" grep -q -F "managed" "$STATE/out"
check "reports the store's entry count only" grep -q -E "pane-themes.d \(2 entries\)" "$STATE/out"
check_not "never prints entry names" grep -q "SENTINEL" "$STATE/out"
check "reports launchd state" grep -q "state = running" "$STATE/out"
check "reports the watcher pid from launchd" grep -q -E "Watcher.*123" "$STATE/out"
check_not "never asks pgrep (it sees every user's processes)" test -s "$STATE/pgrep.log"
equal "status changes nothing" "$(snap "$H")" "$snapshot_before"

begin_case home "status with only the store from before 0.10.0"
run_install
printf '{"favorites":["SECRET-THEME-SENTINEL"]}' > "$(conf_of)/pane-themes.json"
run_install status
equal "status exits 0" "$RC" "0"
check "reports the old file's size and that it is imported at first use" grep -q -E "pane-themes.json \([0-9]+ bytes; the module imports it" "$STATE/out"

begin_case home "status with both the store folder and the old file"
run_install
mkdir -p "$(conf_of)/pane-themes.d/panes"
printf 'rex:t1\n' > "$(conf_of)/pane-themes.d/panes/b1"
printf '{"panes":{"b1":"rex:t1"}}' > "$(conf_of)/pane-themes.json"
cp "$(conf_of)/pane-themes.json" "$(conf_of)/pane-themes.d/legacy-imported.json"
run_install status
equal "status exits 0" "$RC" "0"
check "reports the folder" grep -q -E "pane-themes.d \(1 entries\)" "$STATE/out"
check "an unchanged old file is reported as kept" grep -q -F "is kept as it was imported" "$STATE/out"
printf '{"panes":{"b1":"rex:t2"}}' > "$(conf_of)/pane-themes.json"
run_install status
check "a changed old file is reported as ignored" grep -q -F "differs from what was imported" "$STATE/out"
chmod 000 "$(conf_of)/pane-themes.d/legacy-imported.json"
run_install status
equal "status with an unreadable copy exits 0" "$RC" "0"
check "an unreadable copy is reported as not comparable" grep -q -F "cannot compare" "$STATE/out"
check_not "an unreadable copy is not reported as a difference" grep -q -F "differs" "$STATE/out"
chmod 644 "$(conf_of)/pane-themes.d/legacy-imported.json"
rm -f "$(conf_of)/pane-themes.d/legacy-imported.json"
run_install status
equal "status without a copy exits 0" "$RC" "0"
check "a missing copy is reported as no import" grep -q -F "nothing was imported from it" "$STATE/out"
check_not "a missing copy is not reported as a difference" grep -q -F "differs" "$STATE/out"
check_not "never prints the store contents" grep -q "SECRET-THEME-SENTINEL" "$STATE/out"

begin_case home "status when rex version fails"
run_install
run_install_env "STUB_VERSION_FAIL=1" status
equal "exits 0" "$RC" "0"
check_not "no empty parentheses after the rex path" grep -q -F "()" "$STATE/out"

begin_case "home with spaces" "status: caller store precedence with distinct inventories"
default_store="$(conf_of)/pane-themes.d"
xdg="$H/xdg root"
xdg_store="$xdg/rex/pane-themes.d"
override="$H/chosen [store].json"
override_store="${override%.json}.d"
mkdir -p "$default_store/panes" "$xdg_store/panes" "$override_store/sessions" "$override_store/.tmp" || exit 1
printf 'SECRET-VALUE\n' > "$default_store/panes/SECRET-DEFAULT"
for n in 1 2; do printf '%s\n' "$n" > "$xdg_store/panes/SECRET-XDG-$n"; done
for n in 1 2 3; do printf '%s\n' "$n" > "$override_store/sessions/SECRET-CUSTOM-$n"; done
printf 'not-an-entry\n' > "$override_store/.tmp/SECRET-TEMP"
: > "$STATE/loaded"
before=$(snap "$H")
cp -R "$H" "$STATE/home.before" || exit 1

run_install status
check "default shows the target home's path and its one entry" grep -q -F "$default_store (1 entries)" "$STATE/out"
check_not "default needs no store env diagnostic" grep -q -E 'REX_PANE_THEME_STORE|XDG_CONFIG_HOME' "$STATE/out"
run_with_env "XDG_CONFIG_HOME=$xdg" status
check "absolute XDG selects its own two entries" grep -q -F "$xdg_store (2 entries)" "$STATE/out"
run_with_env "XDG_CONFIG_HOME=$xdg" "REX_PANE_THEME_STORE=$override" status
equal "override status exits 0" "$RC" "0"
check "override wins with its three entries (excluding temp files)" grep -q -F "$override_store (3 entries)" "$STATE/out"
check_not "override reports neither unselected store" grep -q -F -e "$default_store" -e "$xdg_store" "$STATE/out"
check_not "no store names or values in status" grep -q -F 'SECRET-' "$STATE/out"

saved_cwd=$PWD
cd "$H" || exit 1
run_with_env XDG_CONFIG_HOME=relative-xdg REX_PANE_THEME_STORE= status
check "empty override and relative XDG select default" grep -q -F "$default_store (1 entries)" "$STATE/out"
run_with_env 'REX_PANE_THEME_STORE=chosen [store].json' status
cd "$saved_cwd" || exit 1
check "relative override shows its caller-local inventory" grep -q -F 'chosen [store].d (3 entries)' "$STATE/out"
check "relative override identifies the choosing variable" grep -q -F 'REX_PANE_THEME_STORE' "$STATE/out"
equal "status leaves file metadata unchanged" "$(snap "$H")" "$before"
check "status leaves file bytes unchanged" diff -r "$STATE/home.before" "$H"
check "the job remains loaded" test -f "$STATE/loaded"
equal "status asks no job to change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
check_not "no server changes or actions" grep -q -E '^--autostart=false (config reload|actions|do|new|kill)( |$)' "$STATE/rex.log"

begin_case home "status: extensionless legacy override even without a store directory"
legacy="$H/legacy file"
printf '12345\n' > "$legacy"
run_with_env "REX_PANE_THEME_STORE=$legacy" status
equal "exits 0" "$RC" "0"
check "reports the selected legacy file and its byte size" grep -q -F "$legacy (6 bytes;" "$STATE/out"
check "reports the extensionless import target" grep -q -F "$legacy.d" "$STATE/out"
check_not "status does not import the file" test -e "$legacy.d"

begin_case home "status: enumeration failure is not a zero-entry count"
store="$(conf_of)/pane-themes.d"
mkdir -p "$store/sessions" || exit 1
printf 'SECRET-VALUE\n' > "$store/sessions/SECRET-ENTRY"
chmod 000 "$store/sessions" || exit 1
run_install status
equal "exits 0" "$RC" "0"
check "unreadable inventory still names the directory" grep -q -F "$store" "$STATE/out"
check_not "no partial or zero count on an inventory error" grep -q -E '\([0-9]+ entries\)' "$STATE/out"
check_not "no inventory names or values on an error" grep -q -F 'SECRET-' "$STATE/out"
chmod 700 "$store/sessions" || exit 1

begin_case home "status: no server socket and no launchd job"
run_install status
equal "exits 0" "$RC" "0"
check "server state is absent" grep -q -E '^Server:[[:space:]]+absent([[:space:]]|$)' "$STATE/out"
check "job state is not loaded" grep -q -E '^launchd:[[:space:]]+not loaded$' "$STATE/out"
check_not "no metadata query when absent" test -e "$STATE/status_n"

begin_case home "status: watchers and servers that cannot be queried are unknown, not absent"
sock="$H/Library/Application Support/rex/server.sock"
mkdir -p "${sock%/*}" && : > "$sock" && : > "$STATE/loaded" || exit 1
before=$(snap "$H")
run_with_env STUB_SERVER_UP=1 STUB_SERVER_STATUS_FAIL=1 STUB_PRINT_FAULT=always status
equal "exits 0" "$RC" "0"
check "failed status with a socket reports unknown and names the socket" grep -q -F "$sock" "$STATE/out"
check "server state remains unknown" grep -q -E '^Server:[[:space:]]+unknown([[:space:]]|$)' "$STATE/out"
check "job state remains unknown" grep -q -E '^launchd:[[:space:]]+unknown([[:space:]]|$)' "$STATE/out"
check "watcher process state remains unknown" grep -q -E '^Watcher:[[:space:]]+unknown([[:space:]]|$)' "$STATE/out"
check_not "no metadata query in the unknown state" test -e "$STATE/status_n"
check "status leaves the job loaded" test -f "$STATE/loaded"
check "status asks no job to change" test "$(log_calls '^(bootout|bootstrap|kickstart)')" = 0
equal "status does not change the home" "$(snap "$H")" "$before"

begin_case home "status: without a Rex executable the server state is unknown"
run_with_env REX_BIN= PATH=/usr/bin:/bin:/usr/sbin:/sbin status
equal "exits 0" "$RC" "0"
check "missing Rex is not evidence of server absence" grep -q -E '^Server:[[:space:]]+unknown([[:space:]]|$)' "$STATE/out"
check_not "no Rex call without an executable" test -s "$STATE/rex.log"

begin_case home "status: running Rex reports reordered aggregate metadata"
printf '29\n' > "$STATE/gen"
printf 'stand-in-aggregate\n' > "$STATE/hash"
run_with_env STUB_SERVER_UP=1 STUB_STATUS_FORMAT=reordered status
equal "exits 0" "$RC" "0"
check "server state is running" grep -q -E '^Server:[[:space:]]+running([[:space:]]|$)' "$STATE/out"
check "displays the observed generation" grep -q -F 'config generation 29' "$STATE/out"
check "identifies the hash as aggregate" grep -q -F 'aggregate config hash stand-in-aggregate' "$STATE/out"
check_not "status never reloads or invokes actions" grep -q -E '^--autostart=false (config reload|actions|do|new|kill)( |$)' "$STATE/rex.log"

for missing in nogen nohash; do
  begin_case home "status: running Rex with missing metadata ($missing)"
  run_with_env STUB_SERVER_UP=1 "STUB_STATUS_BAD=$missing" status
  equal "exits 0" "$RC" "0"
  check "server state is still running" grep -q -E '^Server:[[:space:]]+running([[:space:]]|$)' "$STATE/out"
  check "a metadata read was attempted" test -s "$STATE/status_n"
  check_not "no complete generation/hash report" grep -q -E 'config generation [0-9]+|aggregate config hash ' "$STATE/out"
done

begin_case home "status: a running server can report an empty config hash"
run_with_env STUB_SERVER_UP=1 STUB_STATUS_EMPTY_HASH_NTH=1 status
equal "exits 0" "$RC" "0"
check "empty hash did not hide the generation" grep -q -F 'config generation 1' "$STATE/out"
check "empty hash is distinct from missing metadata" grep -q -F 'aggregate config hash (empty)' "$STATE/out"

# --- status snapshots and literal store paths -------------------------------------------------------------
watcher_query_only() {
  equal "status exits 0" "$RC" "0"
  equal "exactly one launchctl call, querying this job" "$(< "$STATE/launchctl.log")" 'print gui/501/local.rex.pane-theme-watch'
}

for later_pid in 123 456; do
  begin_case home "status snapshot: first PID survives later PID $later_pid and failed print"
  : > "$STATE/loaded"
  printf '0\n\tstate = running\n\tpid = 123\n' > "$STATE/print.1"
  later_state=running
  if [ "$later_pid" = 456 ]; then later_state=stopping; fi
  printf '0\n\tstate = %s\n\tpid = %s\n' "$later_state" "$later_pid" > "$STATE/print.2"
  printf '5\n' > "$STATE/print.3"
  run_install status
  watcher_query_only
  check "initial job is loaded" grep -q -E '^launchd:[[:space:]]+loaded$' "$STATE/out"
  check "initial state is running" grep -q -E '^[[:space:]]+state = running$' "$STATE/out"
  check "raw PID comes from the first print" grep -q -E '^[[:space:]]+pid = 123$' "$STATE/out"
  check "watcher is running with the same PID" grep -q -E '^Watcher:[[:space:]]+running, pid 123[[:space:]]' "$STATE/out"
  check_not "no later state or PID is shown" grep -q -E '^[[:space:]]+(state = stopping|pid = 456)$' "$STATE/out"
  check "status leaves the job loaded" test -f "$STATE/loaded"
done

begin_case home "status snapshot: loaded with no process even if a later print would find one"
: > "$STATE/loaded"
printf '0\n\tstate = waiting\n' > "$STATE/print.1"
printf '0\n\tstate = running\n\tpid = 456\n' > "$STATE/print.2"
cp "$STATE/print.2" "$STATE/print.3" || exit 1
run_install status
watcher_query_only
check "job is loaded" grep -q -E '^launchd:[[:space:]]+loaded$' "$STATE/out"
check "initial waiting state is shown" grep -q -E '^[[:space:]]+state = waiting$' "$STATE/out"
check "watcher field is rendered" grep -q '^Watcher:' "$STATE/out"
check_not "no process from a later observation" grep -q -E '^[[:space:]]+pid =|^Watcher:[[:space:]]+running' "$STATE/out"
check "status leaves the job loaded" test -f "$STATE/loaded"

for print_rc in 113 5; do
  begin_case home "status snapshot: a failed print ($print_rc) is not parsed"
  if [ "$print_rc" = 5 ]; then : > "$STATE/loaded"; fi
  printf '%s\n\tstate = running\n\tpid = 789\n' "$print_rc" > "$STATE/print.1"
  run_install status
  watcher_query_only
  check_not "no state or PID from failed output" grep -q -E '^[[:space:]]+(state|pid) =|^Watcher:.*789' "$STATE/out"
  if [ "$print_rc" = 113 ]; then
    check "job is absent" grep -q -E '^launchd:[[:space:]]+not loaded$' "$STATE/out"
    check "watcher is not running" grep -q -E '^Watcher:[[:space:]]+not running$' "$STATE/out"
    check_not "status leaves the job absent" test -e "$STATE/loaded"
  else
    check "job is unknown" grep -q -E '^launchd:[[:space:]]+unknown([[:space:]]|$)' "$STATE/out"
    check "watcher is unknown" grep -q -E '^Watcher:[[:space:]]+unknown$' "$STATE/out"
    check "status leaves the job loaded" test -f "$STATE/loaded"
  fi
done

begin_case "home with spaces" "status store path: symlink and dot-dot follow physical traversal"
mkdir -p "$H/real dir/child" "$H/real dir/a.d/panes" "$H/a.d/panes" "$H/cdpath/link" "$H/cdpath/a.d/panes" || exit 1
ln -s 'real dir/child' "$H/link" || exit 1
printf 'rex:physical-one\n' > "$H/real dir/a.d/panes/one"
printf 'rex:physical-two\n' > "$H/real dir/a.d/panes/two"
printf 'rex:logical\n' > "$H/a.d/panes/one"
for n in 1 2 3; do printf 'rex:decoy\n' > "$H/cdpath/a.d/panes/$n"; done
before=$(snap "$H")
cp -R "$H" "$STATE/home.before" || exit 1
saved_cwd=$PWD
cd "$H" || exit 1
run_with_env 'REX_PANE_THEME_STORE=real dir/a.json' status
check "explicit physical path has two entries" grep -q -F 'real dir/a.d (2 entries)' "$STATE/out"
run_with_env REX_PANE_THEME_STORE=a.json status
check "logical sibling has one entry" grep -q -F 'a.d (1 entries)' "$STATE/out"
run_with_env "CDPATH=$H/cdpath" REX_PANE_THEME_STORE=link/../a.json status
cd "$saved_cwd" || exit 1
equal "status exits 0" "$RC" "0"
check "requested spelling displays the physical inventory" grep -q -F 'link/../a.d (2 entries)' "$STATE/out"
equal "status leaves file metadata unchanged" "$(snap "$H")" "$before"
check "status leaves file bytes unchanged" diff -r "$STATE/home.before" "$H"
check "status preserves the link target" test "$(readlink "$H/link")" = 'real dir/child'

# Compare the legacy report data with the ./- control, not the prose. Require a
# nonempty report unique to each spelling and distinct results for equal and different bytes.
legacy_dash_result() {
  /usr/bin/awk -v prefix="            $1 " 'index($0, prefix) == 1 { print substr($0, length(prefix) + 1) }' "$STATE/out"
}

begin_case home "status store path: literal dash and dot-slash dash agree with stdin closed"
mkdir -p "$H/-.d/panes" || exit 1
printf 'rex:fixture\n' > "$H/-.d/panes/one"
printf '{"favorites":[]}\n' > "$H/-"
cp "$H/-" "$STATE/legacy.before" || exit 1
saved_cwd=$PWD
cd "$H" || exit 1
for relation in same different; do
  if [ "$relation" = same ]; then
    cp ./- ./-.d/legacy-imported.json || exit 1
    check "same fixture bytes" cmp -s ./- ./-.d/legacy-imported.json
  else
    printf '{"favorites":["rex:fixture"]}\n' > ./-.d/legacy-imported.json
    check_not "different fixture bytes" cmp -s ./- ./-.d/legacy-imported.json
  fi
  before=$(snap "$H")
  cp -R "$H/-.d" "$STATE/store.$relation" || exit 1
  run_with_env REX_PANE_THEME_STORE=./- status </dev/null
  equal "./- status exits 0" "$RC" "0"
  check "./- inventory preserves its path spelling" grep -q -F './-.d (1 entries)' "$STATE/out"
  control=$(legacy_dash_result ./-)
  check "./- legacy report preserves its path spelling" test -n "$control"
  run_with_env REX_PANE_THEME_STORE=- status </dev/null
  equal "- status exits 0" "$RC" "0"
  check "- inventory preserves its path spelling" grep -q -F 'Store (caller): -.d (1 entries)' "$STATE/out"
  equal "- has the same legacy result as ./- ($relation bytes)" "$(legacy_dash_result -)" "$control"
  if [ "$relation" = same ]; then same_result=$control; else check "the byte change changes the report" test "$control" != "$same_result"; fi
  equal "status leaves file metadata unchanged" "$(snap "$H")" "$before"
  check "status leaves all store bytes unchanged" diff -r "$STATE/store.$relation" "$H/-.d"
  check "status leaves legacy bytes unchanged" cmp -s ./- "$STATE/legacy.before"
done
cd "$saved_cwd" || exit 1

# --- 12. refuse --with-rex-workspaces without offering an install command --------------------------
begin_case home "--with-rex-workspaces"
flag_home_before=$(snap "$H")
run_install --with-rex-workspaces
equal "exits 2" "$RC" "2"
check "names the obsolete option" grep -q -F -- '--with-rex-workspaces' "$STATE/out"
LC_ALL=C grep -qiE 'https?://' "$STATE/out"
equal "no raw URL in the refusal" "$?" "1"
LC_ALL=C grep -qiE '(^|[[:space:]/])(curl|wget)([[:space:]]|$)|[|][[:space:]]*([^[:space:]]*/)?(sh|bash)([[:space:]]|$)' "$STATE/out"
equal "no download or pipe-to-shell command in the refusal" "$?" "1"
check_not "curl not called" test -s "$STATE/curl.log"
check_not "Rex not called" test -s "$STATE/rex.log"
check_not "launchctl not called" test -s "$STATE/launchctl.log"
equal "home is untouched" "$(snap "$H")" "$flag_home_before"
check_not "nothing was installed" test -e "$(conf_of)"

# --- 12b. the sandbox guard accepts only sandbox stand-ins ---------------------------------------
begin_case home "sandboxed home without stand-ins"
env -u REX_KIT_LAUNCHCTL TMPDIR="$SANDBOX" REX_KIT_HOME="$H" REX_BIN="$SANDBOX/bin/rex" REX_KIT_UID=999999 STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" "$INSTALL" status > "$STATE/out" 2>&1
equal "no launchctl stand-in: exits 1" "$?" "1"
check "names REX_KIT_LAUNCHCTL" grep -q -F "REX_KIT_LAUNCHCTL" "$STATE/out"
env -u REX_BIN TMPDIR="$SANDBOX" PATH="/usr/bin:/bin" REX_KIT_HOME="$H" REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" REX_KIT_UID=999999 STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" "$INSTALL" --dry-run > "$STATE/out" 2>&1
equal "no rex stand-in: exits 1" "$?" "1"
check "names REX_BIN" grep -q -F "REX_BIN" "$STATE/out"
equal "nothing was created" "$(find "$H" | wc -l | tr -d ' ')" "1"

# guard_case <description> <REX_BIN> <REX_KIT_LAUNCHCTL> <word the message must contain>
guard_case() {
  begin_case home "guard: $1"
  env -u REX_CONFIG TMPDIR="$SANDBOX" REX_KIT_HOME="$H" REX_BIN="$2" REX_KIT_LAUNCHCTL="$3" REX_KIT_UID=999999 STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" "$INSTALL" status > "$STATE/out" 2>&1
  equal "exits 1" "$?" "1"
  check "names $4" grep -q -F "$4" "$STATE/out"
  check_not "never reached launchctl or rex" test -s "$STATE/launchctl.log"
  equal "nothing was created" "$(find "$H" | wc -l | tr -d ' ')" "1"
}
guard_case "the real launchctl by absolute path" "$SANDBOX/bin/rex" "/bin/launchctl" "REX_KIT_LAUNCHCTL"
guard_case "a bare launchctl" "$SANDBOX/bin/rex" "launchctl" "REX_KIT_LAUNCHCTL"
guard_case "a bare rex" "rex" "$SANDBOX/bin/launchctl" "REX_BIN"
guard_case "the real Rex.app binary" "$HOME/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex" "$SANDBOX/bin/launchctl" "REX_BIN"
guard_case "the system Rex.app path" "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex" "$SANDBOX/bin/launchctl" "REX_BIN"
begin_case home "guard: a link in the sandbox that leads to the real launchctl"
ln -s /bin/launchctl "$SANDBOX/case$CASE_N/launchctl-link"
env -u REX_CONFIG TMPDIR="$SANDBOX" REX_KIT_HOME="$H" REX_BIN="$SANDBOX/bin/rex" REX_KIT_LAUNCHCTL="$SANDBOX/case$CASE_N/launchctl-link" REX_KIT_UID=999999 STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" "$INSTALL" status > "$STATE/out" 2>&1
equal "exits 1" "$?" "1"
check "names REX_KIT_LAUNCHCTL" grep -q -F "REX_KIT_LAUNCHCTL" "$STATE/out"
begin_case home "guard: a stand-in that is not an executable file"
: > "$SANDBOX/case$CASE_N/not-exec"
env -u REX_CONFIG TMPDIR="$SANDBOX" REX_KIT_HOME="$H" REX_BIN="$SANDBOX/bin/rex" REX_KIT_LAUNCHCTL="$SANDBOX/case$CASE_N/not-exec" REX_KIT_UID=999999 STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" "$INSTALL" status > "$STATE/out" 2>&1
equal "exits 1" "$?" "1"
check "names REX_KIT_LAUNCHCTL" grep -q -F "REX_KIT_LAUNCHCTL" "$STATE/out"
begin_case home "guard: stand-ins inside the sandbox are accepted"
run_install status
equal "status exits 0" "$RC" "0"

# --- 16. round 2 ----------------------------------------------------------------------------------------------------

# uninstall rolls back too; the old job starts only on the restored files
begin_case home "uninstall: reload fails, everything is put back"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
run_install_env "STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1" uninstall
equal "exits 1" "$RC" "1"
check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "plist is back in LaunchAgents" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the job is loaded again" test -f "$STATE/loaded"
equal "no backups left behind" "$(find "$H" -name '*.bak-*' | wc -l | tr -d ' ')" "0"
case "$(tail -n 1 "$STATE/bootstrap_seen")" in
  "link=$MODULE init=$(md5 -q "$STATE/init.orig") "*) pass ;;
  *) fail "the job was restarted before its files were back: $(tail -n 1 "$STATE/bootstrap_seen")" ;;
esac

begin_case home "uninstall: the config check after the change fails, everything is put back"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
rm -f "$STATE/check_n"
run_install_env "STUB_CHECK_FAIL_NTH=2" uninstall
equal "exits 1" "$RC" "1"
check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "plist is back in LaunchAgents" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the job is loaded again" test -f "$STATE/loaded"

# a signal in the middle of the apply steps rolls back
begin_case home "SIGTERM while the new job is being bootstrapped: rolled back"
seed_old_install
BG=1 run_install_env "STUB_BOOTSTRAP_HANG_FIRST=1"
n=0; while [ ! -f "$STATE/hanging" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM "$BGPID"
wait "$BGPID"
RC=$?
check "the run did not succeed" test "$RC" != 0
assert_seed_restored

# no predictable temp names; no claim that a job stopped when none was loaded
begin_case home "uninstall with no job loaded"
run_install
rm -f "$STATE/loaded"
run_install uninstall
equal "exits 0" "$RC" "0"
check_not "does not claim a watcher was stopped" grep -q -F "watcher stopped" "$STATE/out"
# The installer lock is held, not recorded, so nothing uses the process id.
check_not "install.sh never uses the process id" grep -q -F '$$' "$INSTALL"

# a module that a helper file still requires is kept, with the watcher
begin_case home "uninstall: a helper file requires pane-theme (no stanza, nothing to edit)"
if need_real "helper file case"; then
  run_install
  printf 'require("pane-theme").setup{}\n' > "$(conf_of)/my-helper.lua"
  printf 'require("my-helper")\n' > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  cp "$(plist_of)" "$STATE/plist.orig"
  : > "$STATE/launchctl.log"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  check "init.lua untouched" cmp -s "$(init_of)" "$STATE/init.orig"
  equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "plist kept in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
  check "the watcher job is still loaded" test -f "$STATE/loaded"
  equal "no bootout call" "$(log_calls '^bootout')" "0"
  check "the config still loads with the link" env REX_CONFIG="$(init_of)" "$REAL_REX" --autostart=false config check
fi

begin_case home "uninstall: stanza plus a helper that requires pane-theme"
if need_real "helper file case"; then
  run_install
  printf 'require("pane-theme").setup{}\n' > "$(conf_of)/my-helper.lua"
  printf 'require("my-helper")\n%s\n' "$STANZA" > "$(init_of)"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  equal "only the stanza is gone" "$(cat "$(init_of)")" 'require("my-helper")'
  equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "the watcher job is still loaded" test -f "$STATE/loaded"
  check "the config still loads" env REX_CONFIG="$(init_of)" "$REAL_REX" --autostart=false config check
fi

begin_case home "uninstall: a config that would not load either way is left alone"
if need_real "broken config case"; then
  run_install
  printf 'require("no-such-module")\n' > "$(init_of)"
  before=$(snap "$H")
  run_install uninstall
  equal "exits 1" "$RC" "1"
  equal "nothing changed" "$(snap "$H")" "$before"
  check "the watcher job is still loaded" test -f "$STATE/loaded"
fi

# names, not counts; rex-workspaces alone registers six actions in these fixtures
begin_case home "a config with six unrelated actions and a commented pane-theme line"
if need_real "action names"; then
  fake_rexws
  printf 'require("rex-workspaces").setup{}\n-- require("pane-theme").setup{}\n' > "$(init_of)"
  run_install
  equal "exits 0" "$RC" "0"
  equal "stanza added" "$(count_in '^-- rex-kit:begin' "$(init_of)")" "1"
  equal "all five pane-theme actions are registered" "$(installed_names)" "$ALL_NAMES"
fi
begin_case home "the legacy line inside a block comment, with six unrelated actions"
if need_real "action names"; then
  fake_rexws
  printf 'require("rex-workspaces").setup{}\n--[[\nrequire("pane-theme").setup{}\n]]\n' > "$(init_of)"
  run_install
  equal "exits 0" "$RC" "0"
  equal "all five pane-theme actions are registered" "$(installed_names)" "$ALL_NAMES"
fi

# legacy bare lines are stripped only when no stanza exists, and never inside a block comment
begin_case home "uninstall leaves a bare line inside a block comment alone"
mkdir -p "$(conf_of)"
printf 'x = 1\n--[[\nrequire("pane-theme").setup{}\n]]\n' > "$(init_of)"
cp "$(init_of)" "$STATE/init.orig"
run_install uninstall
equal "exits 0" "$RC" "0"
check "init.lua untouched" cmp -s "$(init_of)" "$STATE/init.orig"

begin_case home "uninstall with a stanza leaves an active bare line alone"
mkdir -p "$(conf_of)"
ln -s "$MODULE" "$(conf_of)/pane-theme.lua"
printf '%s\n%s\n' "$STANZA" 'require("pane-theme").setup{}' > "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "only the stanza is gone" "$(cat "$(init_of)")" 'require("pane-theme").setup{}'
check "module link kept: the bare line still loads it" test -L "$(conf_of)/pane-theme.lua"

# the running server's config is identified by its generation and hash
begin_case home "the running server reads another config file"
run_install_env "STUB_SERVER_UP=1 STUB_SERVER_READS_OTHER=1"
equal "exits 1" "$RC" "1"
check_not "no init.lua left" test -e "$(init_of)"
check_not "no module link left" test -L "$(conf_of)/pane-theme.lua"
check_not "no plist left" test -e "$(plist_of)"
check_not "no job left loaded" test -f "$STATE/loaded"

begin_case home "the running server reads this config file"
run_install_env "STUB_SERVER_UP=1"
equal "exits 0" "$RC" "0"
equal "the server loaded the config once more" "$(cat "$STATE/gen")" "2"
equal "the server's hash is the installed init.lua's" "$(cat "$STATE/hash")" "$(md5 -q "$(init_of)")"
run_install_env "STUB_SERVER_UP=1" status
check "status shows the server's config generation" grep -q -F "generation" "$STATE/out"

# --- 17. the installer transaction ---------------------------------------------------

# a signal during a rollback that a failed step started does not stop that rollback
begin_case home "install: TERM while a failed reload is being rolled back"
seed_old_install
# Bootout 1 stops the old job; bootout 2 is the rollback stopping the job this run started.
BG=1 run_install_env "STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1 STUB_BOOTOUT_HANG_NTH=2"
signal_at bootout_hang
check "the run did not succeed" test "$RC" != 0
assert_seed_restored

begin_case home "uninstall: TERM while a failed reload is being rolled back"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
rm -f "$STATE/bootstrap_n"
: > "$STATE/rex.log"
# The rollback's bootstrap of the previous job is the first bootstrap of this run.
BG=1 run_install_env "STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1 STUB_BOOTSTRAP_HANG_FIRST=1" uninstall
signal_at hanging
check "the run did not succeed" test "$RC" != 0
check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "plist is back in LaunchAgents" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the job is loaded again" test -f "$STATE/loaded"
equal "the rollback went on to reload the restored config" "$(count_in 'config reload' "$STATE/rex.log")" "2"

# each undo record is written before its side effect, so a
# signal right after any step is undone, and the rollback undoes only what really happened.
# install_signal_after <tool> <target name pattern>: TERM right after that step of an install
# over seed_old_install.
install_signal_after() {
  begin_case home "install: TERM right after $1 of $2"
  seed_old_install
  HANG=1 BG=1 run_install_env "STUB_HANG_TOOL=$1 STUB_HANG_NAME=$2"
  signal_at tool_hang
  check "the run did not succeed" test "$RC" != 0
  assert_seed_restored
}
install_signal_after mv pane-theme.lua
install_signal_after cp 'init.lua.bak-*'
install_signal_after mv init.lua
install_signal_after cp 'local.rex.pane-theme-watch.plist.bak-*'
install_signal_after mv local.rex.pane-theme-watch.plist

# module_file_signal_after <tool> <target name pattern>: the same over a regular module file.
module_file_signal_after() {
  begin_case home "install over a module file: TERM right after $1 of $2"
  mkdir -p "$(conf_of)"
  printf 'old module body\n' > "$(conf_of)/pane-theme.lua"
  HANG=1 BG=1 run_install_env "STUB_HANG_TOOL=$1 STUB_HANG_NAME=$2"
  signal_at tool_hang
  check "the run did not succeed" test "$RC" != 0
  check_not "the module file is not a link" test -L "$(conf_of)/pane-theme.lua"
  check "the module file has its old body" test "$(cat "$(conf_of)/pane-theme.lua")" = "old module body"
  equal "no backups left behind" "$(find "$H" -name '*.bak-*' | wc -l | tr -d ' ')" "0"
}
module_file_signal_after cp 'pane-theme.lua.bak-*'
module_file_signal_after mv pane-theme.lua

begin_case home "fresh install: TERM right after the module link is created"
HANG=1 BG=1 run_install_env "STUB_HANG_TOOL=mv STUB_HANG_NAME=pane-theme.lua"
signal_at tool_hang
check "the run did not succeed" test "$RC" != 0
check_not "no module link left" test -L "$(conf_of)/pane-theme.lua"

# uninstall_signal <description> <NAME=value words>: TERM at a step of an uninstall of a fresh
# install; everything must be back, the job loaded again.
uninstall_signal() {
  begin_case home "uninstall: TERM $1"
  run_install
  cp "$(init_of)" "$STATE/init.orig"
  cp "$(plist_of)" "$STATE/plist.orig"
  HANG=1 BG=1 run_install_env "$2" uninstall
  signal_at "$3"
  check "the run did not succeed" test "$RC" != 0
  check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
  equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "plist is back in LaunchAgents" cmp -s "$(plist_of)" "$STATE/plist.orig"
  check "the job is loaded again" test -f "$STATE/loaded"
  check_not "no bootout is left draining" test -f "$STATE/draining"
  equal "no backups left behind" "$(find "$H" -name '*.bak-*' | wc -l | tr -d ' ')" "0"
  check "another installer can acquire the lock" lock_free
}
uninstall_signal "right after the bootout took effect" "STUB_BOOTOUT_HANG_NTH=1" bootout_hang
uninstall_signal "while the bootout is still draining" "STUB_BOOTOUT_SLOW=10" draining
uninstall_signal "right after the plist is moved aside" "STUB_HANG_TOOL=mv STUB_HANG_NAME=local.rex.pane-theme-watch.plist.bak-*" tool_hang
uninstall_signal "right after init.lua is backed up" "STUB_HANG_TOOL=cp STUB_HANG_NAME=init.lua.bak-*" tool_hang
uninstall_signal "right after init.lua is written" "STUB_HANG_TOOL=mv STUB_HANG_NAME=init.lua" tool_hang
uninstall_signal "right after the module link is removed" "STUB_HANG_TOOL=rm STUB_HANG_NAME=pane-theme.lua" tool_hang

# a loaded job with no plist to load it from again is never booted out
begin_case home "install: the job is loaded but its plist is missing"
seed_old_install
rm -f "$(plist_of)"
sleep 1
before=$(snap "$H")
: > "$STATE/launchctl.log"
run_install
equal "exits 1" "$RC" "1"
equal "nothing changed" "$(snap "$H")" "$before"
check "the job is still loaded" test -f "$STATE/loaded"
equal "no bootout or bootstrap" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

# unloadable_plist_uninstall <description> <what to do to the plist>
unloadable_plist_uninstall() {
  begin_case home "uninstall: the job is loaded but its plist $1"
  run_install
  rm -f "$(plist_of)"
  [ "$2" = dangling ] && ln -s "$H/no-such.plist" "$(plist_of)"
  sleep 1
  before=$(snap "$H")
  : > "$STATE/launchctl.log"
  run_install uninstall
  equal "exits 1" "$RC" "1"
  equal "nothing changed" "$(snap "$H")" "$before"
  check "the job is still loaded" test -f "$STATE/loaded"
  equal "no bootout or bootstrap" "$(log_calls '^(bootout|bootstrap)')" "0"
}
unloadable_plist_uninstall "is missing" missing
unloadable_plist_uninstall "is a link to nothing" dangling

# a failed watcher restart at the end does not undo an install that was checked
# and reloaded; the run fails so the owner restarts the watcher.
begin_case home "the final watcher restart fails"
run_install
printf -- '-- my own line\n' > "$(init_of)"
: > "$STATE/launchctl.log"
run_install_env "STUB_SERVER_UP=1 STUB_KICKSTART_FAIL=1"
equal "exits 1" "$RC" "1"
equal "the restart was tried" "$(log_calls '^kickstart -k gui/501/local.rex.pane-theme-watch')" "1"
equal "init.lua keeps the installed stanza" "$(cat "$(init_of)")" "-- my own line
$STANZA"
equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "plist kept" test -f "$(plist_of)"
check "the job is still loaded" test -f "$STATE/loaded"
equal "the change is kept with its backup" "$(backups init.lua)" "1"
equal "the server loaded the installed config" "$(cat "$STATE/hash")" "$(md5 -q "$(init_of)")"
check "another installer can acquire the lock" lock_free

# one installer at a time changes a home. A second install or uninstall that
# finds a live one changes nothing and fails; status and --dry-run do not wait for it.
begin_case home "an install and an uninstall while another install is applying"
seed_old_install
# Check 1 is the staged one; check 2, of the installed file, waits for the test, then fails.
BG=1 run_install_env "STUB_CHECK_HANG_NTH=2 STUB_CHECK_FAIL_NTH=2"
first=$BGPID
n=0; while [ ! -f "$STATE/check_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the first install reached its installed-config check" test -f "$STATE/check_hang"
: > "$STATE/launchctl.log"
run_install
check "a second install fails" test "$RC" != 0
run_install uninstall
check "an uninstall fails" test "$RC" != 0
equal "neither touched the watcher job" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
run_install status
equal "status still runs" "$RC" "0"
run_install --dry-run
equal "a dry run still runs" "$RC" "0"
: > "$STATE/check_release"
wait "$first"
RC=$?
check "the first install failed its check" test "$RC" != 0
assert_seed_restored

begin_case home "a lock held by a live process"
run_install
mkdir "$(conf_of)/.rex-kit-install.lock"
sleep 30 &
holder=$!
printf '%s\n' "$holder" > "$(conf_of)/.rex-kit-install.lock/pid"
sleep 1
before=$(snap "$H")
: > "$STATE/launchctl.log"
: > "$STATE/rex.log"
run_install
equal "install exits 1" "$RC" "1"
run_install uninstall
equal "uninstall exits 1" "$RC" "1"
equal "nothing changed" "$(snap "$H")" "$before"
equal "the watcher job was not touched" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
check_not "no config was checked or reloaded" grep -q -F "config" "$STATE/rex.log"
equal "the lock still names its owner" "$(cat "$(conf_of)/.rex-kit-install.lock/pid")" "$holder"
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null

# A lock folder of an earlier version is never taken over, whoever made it: an observed pid is no proof of
# ownership. The run refuses and leaves the folder for the owner to remove.
begin_case home "a lock folder left by a process that is gone is not taken over"
mkdir -p "$(conf_of)/.rex-kit-install.lock"
( exit 0 ) &
gone=$!
wait "$gone"
printf '%s\n' "$gone" > "$(conf_of)/.rex-kit-install.lock/pid"
sleep 1
before=$(snap "$H")
: > "$STATE/launchctl.log"
run_install
equal "install exits 1" "$RC" "1"
run_install uninstall
equal "uninstall exits 1" "$RC" "1"
equal "nothing changed, the folder included" "$(snap "$H")" "$before"
equal "the watcher job was not touched" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

# The lock is held on the home folder itself (flock on a read-only descriptor), so any process that holds it
# keeps every installer out, and it goes with its holder.
# hold_home <home>: a process holds the lock on that folder until the test leaves $STATE/hold_release (10 s at
# most); sets HOLDER. hold_ready waits until it holds it.
hold_home() {
  rm -f "$STATE/held" "$STATE/hold_release"
  "$SANDBOX/bin/holder" "$1" "$STATE/held" "$STATE/hold_release" &
  HOLDER=$!
  n=0; while [ ! -f "$STATE/held" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  check "the holder holds the lock" test -f "$STATE/held"
}
release_home() { : > "$STATE/hold_release"; wait "$HOLDER" 2>/dev/null; }

begin_case home "a home whose lock another process holds is left alone"
run_install
sleep 1
before=$(snap "$H")
hold_home "$H"
run_install status
equal "status still runs" "$RC" "0"
: > "$STATE/launchctl.log"
: > "$STATE/rex.log"
run_install
equal "install exits 1" "$RC" "1"
run_install uninstall
equal "uninstall exits 1" "$RC" "1"
ln -s "$H" "$SANDBOX/case$CASE_N/alias"
env -u REX_CONFIG -u XDG_CONFIG_HOME REX_KIT_HOME="$SANDBOX/case$CASE_N/alias" REX_BIN="$SANDBOX/bin/rex" \
  REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" REX_KIT_UID=501 STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" \
  STUB_CONF="$H/.config/rex" TMPDIR="$SANDBOX" PATH="$SANDBOX/bin:$PATH" "$INSTALL" uninstall > "$STATE/out" 2>&1
equal "uninstall through another path to the home exits 1" "$?" "1"
release_home
equal "nothing changed" "$(snap "$H")" "$before"
equal "the watcher job was not touched" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
check_not "no config was checked or reloaded" grep -q -F "config" "$STATE/rex.log"
run_install uninstall
equal "once the holder is gone, uninstall runs" "$RC" "0"

begin_case home "a home that does not exist is refused, not created"
H="$SANDBOX/case$CASE_N/no-such-home"
run_install
equal "install exits 1" "$RC" "1"
check_not "the home was not created" test -e "$H"

# Three runs: A is in its critical section and will fail and roll back; B and C, meanwhile, must not run at all,
# so A's rollback cannot undo a success of theirs. Once A is gone, B runs and its install stays.
begin_case home "three installers: only one at a time, and no success is rolled back by another"
seed_old_install
BG=1 run_install_env "STUB_CHECK_HANG_NTH=2 STUB_CHECK_FAIL_NTH=2"
first=$BGPID
n=0; while [ ! -f "$STATE/check_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "A reached its installed-config check" test -f "$STATE/check_hang"
during=$(snap "$H")
run_install
check "B fails" test "$RC" != 0
run_install uninstall
check "C fails" test "$RC" != 0
equal "B and C changed nothing" "$(snap "$H")" "$during"
: > "$STATE/check_release"
wait "$first"
check "A failed" test "$?" != 0
assert_seed_restored
rm -f "$STATE/check_n"
run_install
equal "B runs once A is gone" "$RC" "0"
equal "B's install stays" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"

begin_case home "TERM in the critical section: the next run is not locked out"
run_install
rm -f "$STATE/check_n"
BG=1 run_install_env "STUB_CHECK_HANG_NTH=1" uninstall
n=0; while [ ! -f "$STATE/check_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the run reached its staged check" test -f "$STATE/check_hang"
kill -TERM "$BGPID"
: > "$STATE/check_release"
wait "$BGPID"
equal "the run stopped on the signal" "$?" "130"
rm -f "$STATE/check_n"
run_install uninstall
equal "the next uninstall runs" "$RC" "0"
check_not "module link removed" test -L "$(conf_of)/pane-theme.lua"

# A run that changes nothing leaves the times of the config folder alone, even when something else changed
# the folder meanwhile.
begin_case home "a refused run does not put back the times of a folder another program changed"
mkdir -p "$(conf_of)"
printf 'x = 1\n' > "$(init_of)"
BG=1 run_install_env "STUB_CHECK_HANG_NTH=1 STUB_CHECK_FAIL_NTH=1"
n=0; while [ ! -f "$STATE/check_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the run reached its staged check" test -f "$STATE/check_hang"
sleep 1
printf 'other\n' > "$(conf_of)/unrelated.txt"
edited=$(stat -f %m "$(conf_of)")
: > "$STATE/check_release"
wait "$BGPID"
equal "the run failed its check" "$?" "1"
equal "the folder keeps the time of the other edit" "$(stat -f %m "$(conf_of)")" "$edited"

# --- 18. which lines of init.lua rex-kit owns -----------------------------------------
# A line is rex-kit's only when Lua reads it as rex-kit's own top-level statement or marker comment:
# never inside a string or a comment, a function body, a table, or the middle of an expression.

# uninstall_keeps <description> <line>...: an installed home whose init.lua is these lines;
# uninstall must leave every byte of it.
uninstall_keeps() {
  local d="$1"; shift
  begin_case home "uninstall leaves init.lua alone: $d"
  run_install
  printf '%s\n' "$@" > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  check "init.lua is byte-identical" cmp -s "$(init_of)" "$STATE/init.orig"
}
uninstall_keeps "the setup line in a comment after a string holding --" 'local separator = "--"; --[[' "$LEGACY_LINE" ']]'
uninstall_keeps "the setup line in a long string" 'local doc = [[' "$LEGACY_LINE" ']]'
uninstall_keeps "a stanza in a level-2 long string that holds ]]" 'local doc = [==[' ']]' "$BEGIN_LINE" "$LEGACY_LINE" "$END_LINE" ']==]'
uninstall_keeps "a stanza in a level-1 long comment" '--[=[' "$BEGIN_LINE" "$LEGACY_LINE" "$END_LINE" ']=]'
uninstall_keeps "the setup line in a comment after an escaped backslash" 'local s = "\\" --[[' "$LEGACY_LINE" ']]'
uninstall_keeps "the setup line in a function body" 'local function later()' "$LEGACY_LINE" 'end'
uninstall_keeps "the setup line in a table" 'local t = {' "$LEGACY_LINE" '}'
if need_real "a setup line that ends an expression"; then
  uninstall_keeps "the setup line that ends an expression" 'local result =' "$LEGACY_LINE" 'local keep = 1'
fi

begin_case home "uninstall removes the real stanza and leaves a copy of it in a long string"
run_install
printf '%s\n' "$STANZA" 'local doc = [[' "$STANZA" ']]' > "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "only the real stanza is gone" "$(cat "$(init_of)")" "local doc = [[
$STANZA
]]"

begin_case home "uninstall removes a stanza that follows a string holding --"
run_install
printf '%s\n' 'local note = "--" -- a note' "$STANZA" > "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "only the stanza is gone" "$(cat "$(init_of)")" 'local note = "--" -- a note'
check_not "module link removed" test -L "$(conf_of)/pane-theme.lua"

begin_case home "uninstall removes a stanza with CRLF line ends"
run_install
printf 'x = 1\r\n%s\r\n%s\r\n%s\r\n' "$BEGIN_LINE" "$LEGACY_LINE" "$END_LINE" > "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "only the stanza is gone" "$(cat "$(init_of)")" "$(printf 'x = 1\r')"

# A real setup line after a string that looks like a comment opener is rex-kit's.
# legacy_after_string <description> <string line>
legacy_after_string() {
  begin_case home "install converts the setup line after $1"
  mkdir -p "$(conf_of)"
  printf '%s\n' "$2" "$LEGACY_LINE" > "$(init_of)"
  run_install
  equal "exits 0" "$RC" "0"
  equal "the setup line became the stanza" "$(cat "$(init_of)")" "$2
$STANZA"
  begin_case home "uninstall removes the setup line after $1"
  run_install
  printf '%s\n' "$2" "$LEGACY_LINE" > "$(init_of)"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  equal "the setup line is gone" "$(cat "$(init_of)")" "$2"
  check_not "module link removed" test -L "$(conf_of)/pane-theme.lua"
}
legacy_after_string "a string holding --[[" 'local s = "--[["'
legacy_after_string "a string with an escaped quote and --[[" 'local s = "a\"--[["'

# install_appends <description> <line>...: install must keep every byte and append one stanza.
install_appends() {
  local d="$1"; shift
  begin_case home "install appends the stanza: $d"
  mkdir -p "$(conf_of)"
  printf '%s\n' "$@" > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  run_install
  equal "exits 0" "$RC" "0"
  equal "the old bytes come first, unchanged" "$(head -c "$(wc -c < "$STATE/init.orig" | tr -d ' ')" "$(init_of)" | md5 -q)" "$(md5 -q "$STATE/init.orig")"
  equal "then the stanza" "$(tail -n 3 "$(init_of)")" "$STANZA"
}
if need_real "stanza copies in strings"; then
  install_appends "the setup line in a long string" 'local doc = [[' "$LEGACY_LINE" ']]'
  install_appends "a stanza in a level-2 long string" 'local doc = [==[' ']]' "$BEGIN_LINE" "$LEGACY_LINE" "$END_LINE" ']==]'
  install_appends "a lone begin marker in a long string" 'local doc = [[' "$BEGIN_LINE" ']]'
  install_appends "the setup line in a function never called" 'local function later()' "$LEGACY_LINE" 'end'
fi

begin_case home "install leaves a setup line that ends an expression (the owner's own code)"
if need_real "a setup line that ends an expression"; then
  mkdir -p "$(conf_of)"
  printf '%s\n' 'local result =' "$LEGACY_LINE" 'local keep = 1' > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  run_install
  equal "exits 0" "$RC" "0"
  check "init.lua is byte-identical" cmp -s "$(init_of)" "$STATE/init.orig"
fi

begin_case home "an unterminated long string: nothing changes"
mkdir -p "$(conf_of)"
printf '%s\n' 'local doc = [[' "$LEGACY_LINE" > "$(init_of)"
sleep 1
before=$(snap "$H")
run_install
equal "install exits 1" "$RC" "1"
equal "nothing changed" "$(snap "$H")" "$before"
run_install uninstall
equal "uninstall exits 1" "$RC" "1"
equal "nothing changed" "$(snap "$H")" "$before"
equal "no launchctl change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

# --- 18b. ownership, round 2 -------------------------------------------------------------
# Rex reads `goto` followed by a newline and the setup line as `goto require`, then a call: the setup line is
# part of the goto, not rex-kit's. Removing it makes the goto jump elsewhere.
begin_case home "uninstall leaves a setup line that a goto on the line before reads as its label"
if need_real "goto and labels"; then
  run_install
  printf '%s\n' 'goto' "$LEGACY_LINE" 'other("ignored").setup{}' '::require::' \
    'rex.action{ name = "owner_first", title = "F", run = function() end }' 'goto done' '::other::' \
    'rex.action{ name = "owner_second", title = "S", run = function() end }' '::done::' > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  check "the goto reaches the first action before" sh -c 'env REX_CONFIG="$1" "$2" --autostart=false config check --json | grep -q owner_first' sh "$(init_of)" "$REAL_REX"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  check "init.lua is byte-identical" cmp -s "$(init_of)" "$STATE/init.orig"
  check "the goto still reaches the first action" sh -c 'env REX_CONFIG="$1" "$2" --autostart=false config check --json | grep -q owner_first' sh "$(init_of)" "$REAL_REX"
  check_not "and not the second" sh -c 'env REX_CONFIG="$1" "$2" --autostart=false config check --json | grep -q owner_second' sh "$(init_of)" "$REAL_REX"
fi

begin_case home "uninstall keeps the last line without a newline as it was"
run_install
{ printf '%s\n' "$STANZA"; printf 'x = 1'; } > "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
check "the last line has no newline added" sh -c 'printf "x = 1" | cmp -s - "$1"' sh "$(init_of)"

begin_case home "install updates an older stanza in a CRLF file with CRLF"
mkdir -p "$(conf_of)"
printf '%s\r\n%s\r\n%s\r\n%s\r\n' 'x = 1' "$BEGIN_LINE" "$LEGACY_LINE" "$END_LINE" > "$(init_of)"
run_install
equal "exits 0" "$RC" "0"
printf '%s\r\n%s\r\n%s\r\n%s\r\n' 'x = 1' "$BEGIN_LINE" "$SETUP_LINE" "$END_LINE" > "$STATE/want"
check "every line keeps its CRLF" cmp -s "$(init_of)" "$STATE/want"

begin_case home "install converts a bare setup line in a CRLF file with CRLF"
mkdir -p "$(conf_of)"
printf '%s\r\n%s\r\n%s\r\n' 'x = 1' "$LEGACY_LINE" 'y = 2' > "$(init_of)"
run_install
equal "exits 0" "$RC" "0"
printf '%s\r\n%s\r\n%s\r\n%s\r\n%s\r\n' 'x = 1' "$BEGIN_LINE" "$SETUP_LINE" "$END_LINE" 'y = 2' > "$STATE/want"
check "every line keeps its CRLF" cmp -s "$(init_of)" "$STATE/want"

begin_case home "a NUL byte in init.lua: nothing changes"
mkdir -p "$(conf_of)"
{ printf -- '-- a\000b tail\n'; printf '%s\n' "$OLD_STANZA"; } > "$(init_of)"
sleep 1
before=$(snap "$H")
run_install
equal "install exits 1" "$RC" "1"
equal "nothing changed" "$(snap "$H")" "$before"
run_install uninstall
equal "uninstall exits 1" "$RC" "1"
equal "nothing changed" "$(snap "$H")" "$before"

begin_case home "a string continued over a CRLF line end is read, not refused"
mkdir -p "$(conf_of)"
printf 'local s = "abc\\\r\ndef"\r\n%s\n' "$STANZA" > "$(init_of)"
cp "$(init_of)" "$STATE/init.orig"
run_install
equal "install exits 0" "$RC" "0"
check "the stanza is already there: init.lua is byte-identical" cmp -s "$(init_of)" "$STATE/init.orig"

begin_case home "a stanza after a label is rex-kit's, and so is one before a label"
mkdir -p "$(conf_of)"
printf '%s\n' 'x = 1' '::top::' > "$(init_of)"
run_install
equal "install exits 0" "$RC" "0"
equal "the stanza follows the label" "$(tail -n 3 "$(init_of)")" "$STANZA"
before=$(snap "$H")
run_install
equal "a second install exits 0" "$RC" "0"
equal "a second install changes nothing" "$(snap "$H")" "$before"
printf '%s\n' "$STANZA" '::after::' 'y = 2' > "$(init_of)"
run_install uninstall
equal "uninstall exits 0" "$RC" "0"
equal "only the stanza is gone" "$(cat "$(init_of)")" '::after::
y = 2'
check_not "module link removed" test -L "$(conf_of)/pane-theme.lua"

# --- 19. the managed line loads the module under pcall ---------------------------------
# has_action <name>: the installed init.lua loads under the real Rex and registers that action.
has_action() {
  env REX_CONFIG="$(init_of)" "$REAL_REX" --autostart=false config check --json 2>/dev/null | grep -q -F "\"name\": \"$1\""
}

# broken_module <description> <module text>: an install, then the module link points at a module that
# fails to load; every other action of init.lua must still be there.
broken_module() {
  begin_case home "a module that fails to load leaves the other actions: $1"
  mkdir -p "$(conf_of)"
  fake_rexws
  printf '%s\n' 'require("rex-workspaces").setup{}' 'rex.action{ name = "mine", title = "M", run = function() end }' > "$(init_of)"
  run_install
  equal "install exits 0" "$RC" "0"
  if [ -n "$2" ]; then printf '%s\n' "$2" > "$SANDBOX/case$CASE_N/bad.lua"; fi
  ln -sfn "$SANDBOX/case$CASE_N/bad.lua" "$(conf_of)/pane-theme.lua"
  check "rex-workspaces actions still register" has_action ws_1
  check "the owner's own action still registers" has_action mine
  check_not "no pane-theme action" has_action pane_theme
}
if need_real "a module that fails to load"; then
  broken_module "the link points at nothing" ""
  broken_module "a syntax error" 'local x ='
  broken_module "an error at the module's top level" 'error("boom")'
fi

begin_case home "the managed line keeps its names to itself"
if need_real "names after the stanza"; then
  mkdir -p "$(conf_of)"
  printf '%s\n' 'pt = "owner"' 'ok = "mine"' "$LEGACY_LINE" 'rex.action{ name = "mine_" .. pt .. ok, title = "M", run = function() end }' > "$(init_of)"
  run_install
  equal "exits 0" "$RC" "0"
  equal "the setup line became the stanza" "$(sed -n 3,5p "$(init_of)")" "$STANZA"
  check "the owner's names are untouched after the stanza" has_action mine_ownermine
  check "the module is set up" has_action pane_theme
  ln -sfn "$SANDBOX/case$CASE_N/missing.lua" "$(conf_of)/pane-theme.lua"
  check "the owner's names are untouched when the module is missing" has_action mine_ownermine
fi

begin_case home "an older stanza is updated once, in place"
mkdir -p "$(conf_of)"
fake_rexws
printf '%s\n' 'require("rex-workspaces").setup{}' "$OLD_STANZA" 'rex.bind("x", "y")' > "$(init_of)"
chmod 600 "$(init_of)"
cp "$(init_of)" "$STATE/init.orig"
run_install --dry-run
equal "dry run exits 0" "$RC" "0"
check "the dry run changes nothing" cmp -s "$(init_of)" "$STATE/init.orig"
run_install
equal "exits 0" "$RC" "0"
equal "the stanza has the current line, in place" "$(cat "$(init_of)")" "require(\"rex-workspaces\").setup{}
$STANZA
rex.bind(\"x\", \"y\")"
equal "init.lua backed up once" "$(backups init.lua)" "1"
check "the backup is the old file" cmp -s "$(conf_of)"/init.lua.bak-* "$STATE/init.orig"
equal "init.lua keeps its mode" "$(mode_of "$(init_of)")" "600"
before=$(snap "$H")
run_install
equal "a second run exits 0" "$RC" "0"
equal "a second run changes nothing" "$(snap "$H")" "$before"

begin_case home "uninstall removes an older stanza"
run_install
printf '%s\n' 'x = 1' "$OLD_STANZA" > "$(init_of)"
run_install uninstall
equal "exits 0" "$RC" "0"
equal "only the stanza is gone" "$(cat "$(init_of)")" 'x = 1'
check_not "module link removed" test -L "$(conf_of)/pane-theme.lua"

begin_case home "status names an older stanza"
run_install
printf '%s\n' "$OLD_STANZA" > "$(init_of)"
run_install status
equal "exits 0" "$RC" "0"
check "says the stanza is the older form" grep -q -F "older form" "$STATE/out"

# A broken module in the checkout still fails the five-name check: nothing is installed.
# checkout_with <module text>: a copy of this checkout whose module is that text; sets CHECKOUT.
checkout_with() {
  CHECKOUT="$SANDBOX/case$CASE_N/checkout"
  mkdir -p "$CHECKOUT/lua" "$CHECKOUT/launchd"
  cp "$INSTALL" "$CHECKOUT/install.sh"
  cp "$REPO/launchd/local.rex.pane-theme-watch.plist.in" "$CHECKOUT/launchd/"
  printf '%s\n' "$1" > "$CHECKOUT/lua/pane-theme.lua"
}
# bad_checkout <description> <module text> <init.lua lines...>
bad_checkout() {
  local d="$1" m="$2" saved="$INSTALL"; shift 2
  begin_case home "a checkout whose module $d is not installed"
  mkdir -p "$(conf_of)"
  fake_rexws
  printf '%s\n' "$@" > "$(init_of)"
  checkout_with "$m"
  sleep 1
  before=$(snap "$H")
  INSTALL="$CHECKOUT/install.sh"
  run_install
  INSTALL="$saved"
  equal "exits 1" "$RC" "1"
  equal "nothing changed" "$(snap "$H")" "$before"
  equal "no launchctl change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
}
if need_real "a broken module in the checkout"; then
  bad_checkout "has a syntax error" 'local x =' 'require("rex-workspaces").setup{}'
  bad_checkout "fails at its top level" 'error("boom")' 'require("rex-workspaces").setup{}'
  bad_checkout "registers no actions" 'return { setup = function() end }' 'require("rex-workspaces").setup{}'
  bad_checkout "fails in setup" 'return { setup = function() error("boom") end }' 'require("rex-workspaces").setup{}'
  bad_checkout "has a syntax error, over an older stanza" 'local x =' 'require("rex-workspaces").setup{}' "$OLD_STANZA"

  # Under pcall a module that fails to load is silent, so install says why from a check of the module alone
  # (this checkout's, in a scratch folder): Rex's message names the module file. init.lua is not run for it.
  bad_checkout "fails at its top level, with the reason" 'error("boom-at-top-level")' 'require("rex-workspaces").setup{}'
  check "says why the module failed" grep -q -F "boom-at-top-level" "$STATE/out"
  equal "the live init.lua was never checked" "$(grep -c -F -x "check REX_CONFIG=$(init_of)" "$STATE/rex.log")" "0"
fi

# status says whether the module loads: only this checkout's module, in a scratch folder, never init.lua.
stages_left() { find "$SANDBOX" -maxdepth 1 -name 'rex-kit-stage-*' | wc -l | tr -d ' '; }
checks_of_init() { grep -c -F -x "check REX_CONFIG=$(init_of)" "$STATE/rex.log"; }

begin_case home "status: the module of this checkout loads"
if need_real "status module check"; then
  run_install
  mkdir -p "$(conf_of)/state"
  printf '%s\n' 'local d = os.getenv("REX_CONFIG"):match("^(.*)/")' 'local f = io.open(d .. "/state/sentinel", "a") f:write("x\n") f:close()' >> "$(init_of)"
  printf 'one\n' > "$(conf_of)/state/sentinel"
  sleep 1
  before=$(snap "$H")
  : > "$STATE/rex.log"
  run_install status
  equal "exits 0" "$RC" "0"
  check "says the module loads" grep -q -F "Module load: ok" "$STATE/out"
  equal "init.lua was never evaluated" "$(checks_of_init)" "0"
  equal "nothing changed (the sentinel of init.lua included)" "$(snap "$H")" "$before"
  equal "no staging folder left" "$(stages_left)" "0"
fi

begin_case home "status: a module of this checkout that fails to load"
if need_real "status module check"; then
  saved="$INSTALL"
  checkout_with 'local x ='
  mkdir -p "$(conf_of)"
  ln -s "$CHECKOUT/lua/pane-theme.lua" "$(conf_of)/pane-theme.lua"
  INSTALL="$CHECKOUT/install.sh"
  run_install status
  INSTALL="$saved"
  equal "exits 0" "$RC" "0"
  check "says the module fails to load" grep -q -F "Module load: FAILS" "$STATE/out"
  equal "no staging folder left" "$(stages_left)" "0"
fi

begin_case home "status: a module link outside this checkout is not loaded"
mkdir -p "$(conf_of)"
printf 'error("never run")\n' > "$SANDBOX/case$CASE_N/other.lua"
ln -s "$SANDBOX/case$CASE_N/other.lua" "$(conf_of)/pane-theme.lua"
run_install status
equal "exits 0" "$RC" "0"
check "says the module was not checked" grep -q -F "Module load: not checked" "$STATE/out"
check_not "no config check ran" grep -q -F "check REX_CONFIG=" "$STATE/rex.log"

# --- 20. no Rex ------------------------------------------------------------------------
# run_norex <installer args...>: a sandboxed run with no rex at all: REX_BIN unset and a PATH without one.
# A sandboxed run never looks for Rex outside the sandbox, so the real Rex.app is not found either.
run_norex() {
  env -u REX_BIN -u REX_CONFIG -u XDG_CONFIG_HOME \
    REX_KIT_HOME="$H" REX_KIT_LAUNCHCTL="$SANDBOX/bin/launchctl" REX_KIT_UID=501 STUB_STATE="$STATE" \
    STUB_SANDBOX="$SANDBOX" STUB_CONF="$H/.config/rex" TMPDIR="$SANDBOX" PATH="/usr/bin:/bin" \
    "$INSTALL" "$@" > "$STATE/out" 2>&1
  RC=$?
}

begin_case home "a sandboxed run without a rex stand-in finds no Rex outside the sandbox"
run_install
before=$(snap "$H")
run_norex status
equal "status exits 0" "$RC" "0"
check "says Rex was not found" grep -q -F "not found" "$STATE/out"
equal "nothing changed" "$(snap "$H")" "$before"

# Without Rex, nothing the config loads can be checked: uninstall changes nothing that needs a check.
norex_uninstall() {
  begin_case home "uninstall without Rex leaves a managed install alone$1"
  fake_rexws
  printf 'require("rex-workspaces").setup{}\n' > "$(init_of)"
  run_install
  sleep 1
  before=$(snap "$H")
  : > "$STATE/launchctl.log"
  run_norex uninstall $2
  equal "exits 1" "$RC" "1"
  equal "nothing changed" "$(snap "$H")" "$before"
  check "the job is still loaded" test -f "$STATE/loaded"
  equal "no launchctl change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
}
norex_uninstall "" ""
norex_uninstall " (dry run)" --dry-run

# Whether the config still needs the watcher is a question for Rex too: without it, the watcher stays even
# when nothing else would change.
begin_case home "uninstall without Rex leaves the watcher alone too"
run_install
printf 'x = 1\n' > "$(init_of)"
ln -sfn /somewhere/else/pane-theme.lua "$(conf_of)/pane-theme.lua"
sleep 1
before=$(snap "$H")
: > "$STATE/launchctl.log"
run_norex uninstall
equal "exits 1" "$RC" "1"
equal "nothing changed" "$(snap "$H")" "$before"
check "the job is still loaded" test -f "$STATE/loaded"
equal "no launchctl change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

# --- 21. while the config still loads the module, its watcher stays -------------------
# direct_reference <description> <keep the stanza: 1|0>
direct_reference() {
  begin_case home "uninstall with a direct reference to the module keeps the watcher: $1"
  run_install
  if [ "$2" = 0 ]; then : > "$(init_of)"; fi
  printf 'local pt = require("pane-theme")\npt.setup{}\n' >> "$(init_of)"
  cp "$(plist_of)" "$STATE/plist.orig"
  : > "$STATE/launchctl.log"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  check "the reference is left" grep -q -F 'local pt = require("pane-theme")' "$(init_of)"
  check_not "no stanza left" grep -q -F 'rex-kit:begin' "$(init_of)"
  equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "plist kept in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
  check "the watcher job is still loaded" test -f "$STATE/loaded"
  equal "no bootout call" "$(log_calls '^bootout')" "0"
}
direct_reference "with the stanza" 1
direct_reference "without a stanza" 0

# --- 22. an uninstall whose bootout outlasts the wait ----------------------------------
# The job is still draining when the wait gives up; it finishes draining afterwards. The run must not leave
# it stopped: like install, it rolls back and loads the job again once it is gone.
job_loaded_now() { STUB_STATE="$STATE" "$SANDBOX/bin/launchctl" print "gui/501/local.rex.pane-theme-watch" >/dev/null 2>&1; }
begin_case home "uninstall: the bootout outlasts the wait"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
run_install_env "STUB_BOOTOUT_SLOW=6 REX_KIT_BOOTOUT_WAIT=1" uninstall
equal "exits 1" "$RC" "1"
check "init.lua unchanged" cmp -s "$(init_of)" "$STATE/init.orig"
check "plist in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check_not "no bootout is left draining" test -f "$STATE/draining"
check "the job is loaded after the drain" job_loaded_now

# When both waits expire, verify the unresolved drain and preserved files rather
# than matching the wording of the recovery diagnostic.
begin_case home "uninstall: the bootout outlasts both waits"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
rm -f "$STATE/bootstrap_n"
run_install_env "STUB_BOOTOUT_SLOW=30 REX_KIT_BOOTOUT_WAIT=1" uninstall
equal "exits 1" "$RC" "1"
check "the previous job was still stopping at the end" test -f "$STATE/draining"
check_not "it was not loaded again" test -f "$STATE/bootstrap_n"
check "init.lua unchanged" cmp -s "$(init_of)" "$STATE/init.orig"
check "plist in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
equal "only one stop was attempted" "$(log_calls '^bootout')" "1"

begin_case home "uninstall: a bootout that fails leaves the job as it was (control)"
run_install
run_install_env "STUB_BOOTOUT_FAIL=1" uninstall
equal "exits 1" "$RC" "1"
check "the job is still loaded" job_loaded_now
check_not "no drain started" test -f "$STATE/draining"

# undo_rm_fails <description> <file name pattern>: a fresh install whose bootstrap fails, and whose rollback
# cannot remove that new file; the run must leave it (that the rollback counts as incomplete is pinned in
# section 30).
undo_rm_fails() {
  begin_case home "fresh install, failed bootstrap, the rollback cannot remove $1"
  HANG=1 run_install_env "STUB_BOOTSTRAP_FAIL=1 STUB_FAIL_TOOL=rm STUB_FAIL_NAME=$2"
  equal "exits 1" "$RC" "1"
  check "$1 is left" test -e "$H/$3" -o -L "$H/$3"
  check_not "no new watcher running" test -f "$STATE/loaded"
  check "the installer released the lock" lock_free
}
undo_rm_fails "the new init.lua" init.lua .config/rex/init.lua
undo_rm_fails "the new plist" local.rex.pane-theme-watch.plist Library/LaunchAgents/local.rex.pane-theme-watch.plist
undo_rm_fails "the new module link" pane-theme.lua .config/rex/pane-theme.lua

# A deletion before the bootout is noticed before disturbing the old registration.
begin_case home "the prior plist disappears after planning, before any bootout"
seed_old_install
HANG=1 BG=1 run_install_env "STUB_HANG_TOOL=mv STUB_HANG_NAME=pane-theme.lua STUB_BOOTSTRAP_FAIL=1"
n=0; while [ ! -f "$STATE/tool_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
rm -f "$(plist_of)"
wait "$BGPID"
RC=$?
equal "exits 1" "$RC" "1"
check "the previous job remains loaded" test -f "$STATE/loaded"
check_not "plist deletion is respected" test -e "$(plist_of)"
equal "no stop or bootstrap when the prior plist disappeared" "$(log_calls '^(bootout|bootstrap)')" "0"

# --- 23. the staged config is a private copy -----------------------------------------
# Lua that writes next to the config it was loaded from (found through REX_CONFIG) must write into the
# copy during a dry run or a refused change, never into the live folder. Fixtures never write through
# $HOME: these runs keep the real one.
WRITER='local d = os.getenv("REX_CONFIG"):match("^(.*)/")
local f = assert(io.open(d .. "/state/sentinel", "a")) f:write("x\n") f:close()
local g = assert(io.open(d .. "/cache.txt", "a")) g:write("x\n") g:close()'
# seed_writer: a config folder whose init.lua runs WRITER.
seed_writer() {
  mkdir -p "$(conf_of)/state"
  printf 'one\n' > "$(conf_of)/state/sentinel"
  printf 'one\n' > "$(conf_of)/cache.txt"
  printf '%s\n' "$WRITER" > "$(init_of)"
}
if need_real "writes during the staged check"; then
  dry_run_banner='Prism dry run: the installer will not apply this plan. Config Lua can still change files.'
  begin_case home "install --dry-run: the config's own writes stay in the staged copy"
  seed_writer
  sleep 1
  before=$(snap "$H")
  run_install --dry-run
  equal "exits 0" "$RC" "0"
  equal "nothing changed" "$(snap "$H")" "$before"
  check "install dry run warns that config Lua can still change files" grep -q -x -F "$dry_run_banner" "$STATE/out"

  begin_case home "a refused install: the config's own writes stay in the staged copy"
  seed_writer
  checkout_with 'return { setup = function() error("boom") end }'
  sleep 1
  before=$(snap "$H")
  saved="$INSTALL"; INSTALL="$CHECKOUT/install.sh"
  run_install
  INSTALL="$saved"
  equal "exits 1" "$RC" "1"
  equal "nothing changed" "$(snap "$H")" "$before"
  check "missing actions refusal says the installer did not apply the plan" grep -q -F "$REFUSAL_MESSAGE" "$STATE/out"

  begin_case home "uninstall --dry-run: the config's own writes stay in the staged copy"
  seed_writer
  run_install
  sleep 1
  before=$(snap "$H")
  run_install uninstall --dry-run
  equal "exits 0" "$RC" "0"
  equal "nothing changed" "$(snap "$H")" "$before"
  check "uninstall dry run warns that config Lua can still change files" grep -q -x -F "$dry_run_banner" "$STATE/out"

  # Checks after the change run in a private copy too: a failed install or uninstall leaves the config's
  # own files as they were, and no check ever runs the live init.lua.
  begin_case home "a failed install leaves what the config writes next to itself as it was"
  seed_writer
  sleep 1
  before=$(snap "$(conf_of)/state")
  cache=$(cat "$(conf_of)/cache.txt")
  run_install_env "STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1"
  equal "exits 1" "$RC" "1"
  equal "the state folder is as it was" "$(snap "$(conf_of)/state")" "$before"
  equal "cache.txt is as it was" "$(cat "$(conf_of)/cache.txt")" "$cache"
  equal "the live init.lua was never checked" "$(checks_of_init)" "0"

  begin_case home "a failed uninstall leaves what the config writes next to itself as it was"
  run_install
  printf '%s\n' "$WRITER" >> "$(init_of)"
  mkdir -p "$(conf_of)/state"
  printf 'one\n' > "$(conf_of)/state/sentinel"
  printf 'one\n' > "$(conf_of)/cache.txt"
  sleep 1
  before=$(snap "$(conf_of)/state")
  : > "$STATE/rex.log"
  run_install_env "STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1" uninstall
  equal "exits 1" "$RC" "1"
  equal "the state folder is as it was" "$(snap "$(conf_of)/state")" "$before"
  equal "cache.txt is as it was" "$(cat "$(conf_of)/cache.txt")" "one"
  equal "the live init.lua was never checked" "$(checks_of_init)" "0"

  # A write by an absolute path is not caught: the documented limit, pinned with a sentinel outside the
  # home and inside the test's scratch folder.
  begin_case home "a write by an absolute path still happens in a dry run (the documented limit)"
  mkdir -p "$(conf_of)" "$SANDBOX/case$CASE_N/abs"
  printf 'one\n' > "$SANDBOX/case$CASE_N/abs/sentinel"
  printf 'local f = assert(io.open("%s", "a")) f:write("x\\n") f:close()\n' "$SANDBOX/case$CASE_N/abs/sentinel" > "$(init_of)"
  sleep 1
  before=$(snap "$H")
  run_install --dry-run
  equal "exits 0" "$RC" "0"
  equal "the home is unchanged" "$(snap "$H")" "$before"
  equal "the absolute sentinel was written" "$(cat "$SANDBOX/case$CASE_N/abs/sentinel")" "one
x"

  for operation in install uninstall; do
    begin_case home "$operation refuses an invalid config that writes by absolute path"
    if [ "$operation" = uninstall ]; then
      run_install
      equal "fixture install exits 0" "$RC" "0"
    else
      mkdir -p "$(conf_of)"
    fi
    sentinel="$SANDBOX/case$CASE_N/refusal-sentinel"
    printf 'local f = assert(io.open("%s", "a")) f:write("x\\n") f:close()\nerror("refuse-after-write")\n' "$sentinel" >> "$(init_of)"
    sleep 1
    before=$(snap "$H")
    run_install "$operation"
    equal "exits 1" "$RC" "1"
    check "reports the Lua failure" grep -q -F 'refuse-after-write' "$STATE/out"
    check "says the installer did not apply the plan" grep -q -F "$REFUSAL_MESSAGE" "$STATE/out"
    check_not "does not claim no files changed" grep -q -E 'Nothing was changed|was not touched' "$STATE/out"
    equal "the home is unchanged" "$(snap "$H")" "$before"
    check "the absolute sentinel was written before the refusal" grep -q -x -F x "$sentinel"
  done

  begin_case home "a hidden helper file is part of the staged config"
  mkdir -p "$(conf_of)"
  printf 'rex.action{ name = "local_x", title = "L", run = function() end }\n' > "$(conf_of)/.local.lua"
  printf 'dofile(os.getenv("REX_CONFIG"):match("^(.*)/") .. "/.local.lua")\n' > "$(init_of)"
  run_install
  equal "exits 0" "$RC" "0"
  check "the helper's action registers" has_action local_x
  check "the module is set up" has_action pane_theme
fi

begin_case home "the staged copy has dotfiles but no store, lock, backup or temp file, and no link but the module's"
mkdir -p "$(conf_of)/.hidden" "$(conf_of)/pane-themes.d/panes" "$(conf_of)/pane-themes.d.migrating-1" \
  "$(conf_of)/.rex-kit-install.lock" "$(conf_of)/.rex-kit-install.lock.old-1" "$(conf_of)/.pane-theme.lua.link-1"
printf 'x\n' > "$(conf_of)/.hidden/a"
printf 'x\n' > "$(conf_of)/.local.lua"
printf 'x\n' > "$(conf_of)/workspaces.json"
printf 'x\n' > "$(conf_of)/.init.lua.tmp-1"
printf 'x\n' > "$(conf_of)/init.lua.bak-1"
printf '{}' > "$(conf_of)/pane-themes.json"
printf 'x = 1\n' > "$(init_of)"
sleep 30 &
holder=$!
printf '%s\n' "$holder" > "$(conf_of)/.rex-kit-install.lock/pid"
run_install --dry-run
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
equal "dry run exits 0" "$RC" "0"
check "a staged config folder was checked" test -s "$STATE/staged.ls"
check "dotfiles are staged" grep -q -x -F ".local.lua" "$STATE/staged.ls"
check "hidden folders are staged" grep -q -x -F ".hidden" "$STATE/staged.ls"
check "other files are staged" grep -q -x -F "workspaces.json" "$STATE/staged.ls"
check_not "no store, lock, backup or temp name is staged" grep -q -E '^(pane-themes|\.rex-kit-install\.lock|\.pane-theme\.lua\.link-|.*\.tmp-|.*\.bak-)' "$STATE/staged.ls"
equal "the only links in the stage are the module's" "$(sed 's|.*/conf/||' "$STATE/staged.links" | sort -u | tr '\n' ' ')" "pane-theme.lua "

# unsafe_entry <description> <command that makes the entry>: staging refuses to copy it, and changes nothing.
unsafe_entry() {
  begin_case home "staging refuses $1"
  mkdir -p "$(conf_of)" "$SANDBOX/case$CASE_N/outside/state"
  printf 'one\n' > "$SANDBOX/case$CASE_N/outside/state/sentinel"
  printf 'x = 1\n' > "$(init_of)"
  eval "$2"
  sleep 1
  before=$(snap "$H")
  outside=$(snap "$SANDBOX/case$CASE_N/outside")
  run_install --dry-run
  equal "exits 1" "$RC" "1"
  equal "nothing changed" "$(snap "$H")" "$before"
  equal "nothing changed outside the home either" "$(snap "$SANDBOX/case$CASE_N/outside")" "$outside"
  check_not "no config check ran" grep -q -F "check REX_CONFIG=" "$STATE/rex.log"
}
# The config writes through this link when it is staged as a link: the sentinel is outside the home, where
# snap "$H" cannot see it.
unsafe_entry "a link to a folder outside the home" 'ln -s "$SANDBOX/case$CASE_N/outside/state" "$(conf_of)/state" && printf "%s\n" "$WRITER" > "$(init_of)"'
unsafe_entry "a link inside a staged folder" 'mkdir -p "$(conf_of)/sub" && ln -s "$SANDBOX/case$CASE_N/outside/state/sentinel" "$(conf_of)/sub/s"'
unsafe_entry "a link to nothing" 'ln -s "$SANDBOX/case$CASE_N/outside/nothing" "$(conf_of)/gone"'
unsafe_entry "a link to the store" 'mkdir -p "$(conf_of)/pane-themes.d/panes" && ln -s pane-themes.d "$(conf_of)/themes"'
unsafe_entry "a named pipe" 'mkdir -p "$(conf_of)/sub" && mkfifo "$(conf_of)/sub/pipe"'
unsafe_entry "more than 16 MiB" 'mkdir -p "$(conf_of)/big" && dd if=/dev/zero of="$(conf_of)/big/blob" bs=1024 count=16385 2>/dev/null'

begin_case home "16 MiB exactly is staged"
mkdir -p "$(conf_of)/big"
dd if=/dev/zero of="$(conf_of)/big/blob" bs=1024 count=16384 2>/dev/null
printf 'x = 1\n' > "$(init_of)"
run_install --dry-run
equal "exits 0" "$RC" "0"
check "the folder was staged" grep -q -x -F "big" "$STATE/staged.ls"

begin_case home "TERM during the staged check: the staged copy is removed"
mkdir -p "$(conf_of)"
printf 'x\n' > "$(conf_of)/.local.lua"
BG=1 run_install_env "STUB_CHECK_HANG_NTH=1" --dry-run
n=0; while [ ! -f "$STATE/check_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the run reached the staged check" test -f "$STATE/check_hang"
kill -TERM "$BGPID"
: > "$STATE/check_release"
wait "$BGPID"
RC=$?
equal "the run stopped on the signal" "$RC" "130"
equal "no staging folder left" "$(stages_left)" "0"

# Copies of read-only folders are removed too, and a run that stages twice starts each check from a fresh
# copy. The live folder keeps its bytes and modes.
begin_case home "read-only folders: the staged copies are removed, the originals are as they were"
mkdir -p "$(conf_of)/ro/sub"
printf 'x\n' > "$(conf_of)/ro/sub/f"
chmod 555 "$(conf_of)/ro/sub" "$(conf_of)/ro"
printf 'x = 1\n' > "$(init_of)"
sleep 1
before=$(snap "$(conf_of)/ro")
run_install --dry-run
equal "dry run exits 0" "$RC" "0"
equal "no staging folder left" "$(stages_left)" "0"
run_install
equal "install exits 0" "$RC" "0"
run_install uninstall
equal "uninstall (two staged checks) exits 0" "$RC" "0"
equal "no staging folder left" "$(stages_left)" "0"
equal "the read-only folders are as they were" "$(snap "$(conf_of)/ro")" "$before"
chmod 755 "$(conf_of)/ro/sub" "$(conf_of)/ro"

# The size of the copy must be known: a size that cannot be read refuses before any check runs.
# stat_fails <where> <switch>
stat_fails() {
  begin_case home "staging refuses when the size of the $1 cannot be read"
  mkdir -p "$(conf_of)/sub"
  printf 'x\n' > "$(conf_of)/sub/f"
  printf 'x = 1\n' > "$(init_of)"
  sleep 1
  before=$(snap "$H")
  HANG=1 run_install_env "STUB_STAT_FAIL=$2" --dry-run
  equal "exits 1" "$RC" "1"
  equal "nothing changed" "$(snap "$H")" "$before"
  check_not "no config check ran" grep -q -F "check REX_CONFIG=" "$STATE/rex.log"
  equal "no staging folder left" "$(stages_left)" "0"
}
stat_fails "live files" source
stat_fails "staged copy" copy

begin_case home "a file that grows past the limit while it is copied is refused (control)"
mkdir -p "$(conf_of)/big"
dd if=/dev/zero of="$(conf_of)/big/blob" bs=1024 count=15360 2>/dev/null
printf 'x = 1\n' > "$(init_of)"
HANG=1 run_install_env "STUB_GROW_NAME=big STUB_GROW_FILE=$(conf_of)/big/blob STUB_GROW_KB=2048" --dry-run
equal "exits 1" "$RC" "1"
check "the file did grow during the copy" test -f "$STATE/grown"
check_not "no config check ran" grep -q -F "check REX_CONFIG=" "$STATE/rex.log"
equal "no staging folder left" "$(stages_left)" "0"

# --- 24. uninstall finds a config that still loads the module, however it finds it ------
# still_loaded <description> <helper.lua text or ""> <init.lua lines...>: the config reaches the module in a way
# a staged folder without the link does not stop (an absolute path, a built name, pcall); uninstall must keep
# the link, the plist and the job, remove only the stanza, and never stop the watcher. @H@ in the texts is
# this case's home.
still_loaded() {
  local d="$1" helper="$2" l; shift 2
  begin_case home "uninstall keeps a module the config still loads: $d"
  run_install
  if [ -n "$helper" ]; then printf '%s\n' "${helper//@H@/$H}" > "$(conf_of)/my-helper.lua"; fi
  : > "$(init_of)"
  for l in "$@"; do printf '%s\n' "${l//@H@/$H}" >> "$(init_of)"; done
  cp "$(init_of)" "$STATE/init.want"
  printf '%s\n' "$STANZA" >> "$(init_of)"
  cp "$(plist_of)" "$STATE/plist.orig"
  : > "$STATE/launchctl.log"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  check "only the stanza is gone" cmp -s "$(init_of)" "$STATE/init.want"
  equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "plist kept in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
  check "the watcher job is still loaded" test -f "$STATE/loaded"
  equal "the watcher was never stopped" "$(log_calls '^bootout')" "0"
  check "the config still loads" env REX_CONFIG="$(init_of)" "$REAL_REX" --autostart=false config check
}
if need_real "the uninstall probe"; then
  still_loaded "a built name through the live folder's absolute path" "" \
    'package.path = "@H@/.config/rex/?.lua;" .. package.path' 'local name = "pane" .. "-theme"' 'local m = require(name)'
  still_loaded "a built name in a helper file" 'local n = "pane" .. "-theme"
return require(n)' 'require("my-helper")'
  still_loaded "dofile of the live module by absolute path" 'dofile("@H@/.config/rex/pane-theme.lua")' 'require("my-helper")'
  still_loaded "an optional require under pcall in a helper file" 'pcall(require, "pane-theme")' 'require("my-helper")'
  still_loaded "a require inside an action of a helper file" \
    'rex.action{ name = "lazy", title = "L", run = function() require("pane-theme") end }' 'require("my-helper")'
  # On a case-insensitive file system the module answers to any case of its name.
  if [ -e "$SANDBOX/bin/REX" ]; then
    still_loaded "an optional dofile by a path in another case, built" \
      'local ok, m = pcall(dofile, "@H@/.config/rex/" .. "PANE-" .. "THEME.LUA")
if ok then m.setup{} end' 'require("my-helper")'
  else
    echo "  SKIP: case-folded path (this file system is case-sensitive)"
  fi

  # The link is another checkout's, so this uninstall does not remove it; whether the watcher goes is still
  # decided by what the config needs.
  begin_case home "uninstall keeps the watcher for a helper that needs another checkout's module"
  run_install
  checkout_with "$(cat "$MODULE")"
  ln -sfn "$CHECKOUT/lua/pane-theme.lua" "$(conf_of)/pane-theme.lua"
  printf '%s\n' 'local n = "pane" .. "-theme"' 'require(n).setup{}' > "$(conf_of)/my-helper.lua"
  printf '%s\n' 'require("my-helper")' "$STANZA" > "$(init_of)"
  cp "$(plist_of)" "$STATE/plist.orig"
  : > "$STATE/launchctl.log"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  equal "only the stanza is gone" "$(cat "$(init_of)")" 'require("my-helper")'
  equal "the other checkout's link is left" "$(readlink "$(conf_of)/pane-theme.lua")" "$CHECKOUT/lua/pane-theme.lua"
  check "plist kept in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
  check "the watcher job is still loaded" test -f "$STATE/loaded"
  equal "the watcher was never stopped" "$(log_calls '^bootout')" "0"

  begin_case home "uninstall removes the module when the config only adds search paths"
  run_install
  printf '%s\n' "package.path = \"$H/.config/rex/?.lua;\" .. package.path" "$STANZA" > "$(init_of)"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  check_not "module link removed" test -L "$(conf_of)/pane-theme.lua"
  check_not "the watcher job is stopped" test -f "$STATE/loaded"
fi

# A probe that cannot show it ran proves nothing: the module stays.
begin_case home "uninstall keeps the module when the probe did not run"
run_install
cp "$(plist_of)" "$STATE/plist.orig"
run_install_env "STUB_REAL_REX= STUB_NO_CANARY=1" uninstall
equal "exits 0" "$RC" "0"
check_not "the stanza is gone" grep -q -F 'rex-kit:begin' "$(init_of)"
equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "plist kept in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the watcher job is still loaded" test -f "$STATE/loaded"

# --- 25. a changed config needs proof that the server loaded it ---------------------
# The reload is verified from server.status as JSON: any key order or layout, generation an integer, hash a
# string. When init.lua changed and that proof is missing, the change is rolled back.
# reload_rolled_back <description> <NAME=value words>: an install over seed_old_install (init.lua changes).
reload_rolled_back() {
  begin_case home "install: $1: rolled back"
  seed_old_install
  run_install_env "STUB_SERVER_UP=1 $2"
  equal "exits 1" "$RC" "1"
  assert_seed_restored
}
reload_rolled_back "reordered metadata from a server that reads another file" "STUB_STATUS_FORMAT=reordered STUB_SERVER_READS_OTHER=1"
reload_rolled_back "multi-line metadata from a server that reads another file" "STUB_STATUS_FORMAT=pretty STUB_SERVER_READS_OTHER=1"
reload_rolled_back "server.status fails" "STUB_STATUS_FAIL=1"
reload_rolled_back "server.status fails after the reload" "STUB_STATUS_FAIL_NTH=2"
reload_rolled_back "no generation" "STUB_STATUS_BAD=nogen"
reload_rolled_back "a generation that is a string of digits" "STUB_STATUS_BAD=strgen"
reload_rolled_back "a generation that is not whole" "STUB_STATUS_BAD=floatgen"
reload_rolled_back "no hash" "STUB_STATUS_BAD=nohash"
reload_rolled_back "a hash that is a number" "STUB_STATUS_BAD=numhash"
reload_rolled_back "a missing server instance" "STUB_INSTANCE_BAD=missing"
reload_rolled_back "a nonstring server instance" "STUB_INSTANCE_BAD=nonstring"
reload_rolled_back "an empty server instance" "STUB_INSTANCE_BAD=empty"
reload_rolled_back "a different server instance after reload" "STUB_INSTANCE_BAD=changed"
reload_rolled_back "a different server instance with a trailing newline" "STUB_INSTANCE_BAD=newline"

# reload_verified <description> <layout>: a fresh install against a server that reads this file.
reload_verified() {
  begin_case home "install: $1 from a server that reads this file: verified"
  run_install_env "STUB_SERVER_UP=1 STUB_STATUS_FORMAT=$2"
  equal "exits 0" "$RC" "0"
  equal "module link installed" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  equal "the server loaded the installed config" "$(cat "$STATE/hash")" "$(md5 -q "$(init_of)")"
}
reload_verified "an extra key between generation and hash" extra
reload_verified "reordered metadata" reordered
reload_verified "multi-line metadata" pretty

begin_case home "a re-run that changes no file is not rolled back when server.status fails"
run_install
before=$(snap "$H")
run_install_env "STUB_SERVER_UP=1 STUB_STATUS_FAIL=1"
equal "exits 0" "$RC" "0"
equal "nothing changed" "$(snap "$H")" "$before"

begin_case home "uninstall: server.status fails: rolled back"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
run_install_env "STUB_SERVER_UP=1 STUB_STATUS_FAIL=1" uninstall
equal "exits 1" "$RC" "1"
check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "plist is back in LaunchAgents" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the job is loaded again" test -f "$STATE/loaded"

# A failed `server status` is not proof that no server runs: only a missing server socket is. When the socket
# is there and init.lua changed, the change is rolled back; with no socket, it is an install with no server.
sock_of() { printf '%s' "$H/Library/Application Support/rex/server.sock"; }
make_sock() { mkdir -p "$(dirname "$(sock_of)")" && : > "$(sock_of)"; }
begin_case home "install: unknown server before apply must not churn the watcher"
seed_old_install
make_sock
before=$(snap "$H")
run_install_env "STUB_SERVER_UP=1 STUB_SERVER_STATUS_FAIL=1"
equal "exits 1" "$RC" "1"
equal "home is unchanged" "$(snap "$H")" "$before"
equal "watcher never touched" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
assert_seed_restored

begin_case home "install: server becomes unknown only after apply: rolled back"
seed_old_install
make_sock
run_install_env "STUB_SERVER_UP=1 STUB_SERVER_STATUS_FAIL_NTH=2"
equal "exits 1" "$RC" "1"
equal "no reload when server is unknown" "$(count_in 'config reload' "$STATE/rex.log")" "0"
assert_seed_restored

begin_case home "install: no server and no socket: installed, no reload (control)"
run_install
equal "exits 0" "$RC" "0"
check_not "no reload" grep -q -F "config reload" "$STATE/rex.log"

begin_case home "a re-run that changes no file is not rolled back when server status fails"
run_install
make_sock
before=$(snap "$H")
run_install_env "STUB_SERVER_UP=1 STUB_SERVER_STATUS_FAIL=1"
equal "exits 0" "$RC" "0"
equal "nothing changed" "$(snap "$H")" "$before"

begin_case home "uninstall: unknown server before apply must not churn the watcher"
run_install
make_sock
before=$(snap "$H")
: > "$STATE/launchctl.log"
run_install_env "STUB_SERVER_UP=1 STUB_SERVER_STATUS_FAIL=1" uninstall
equal "exits 1" "$RC" "1"
equal "home is unchanged" "$(snap "$H")" "$before"
equal "watcher never touched" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

begin_case home "uninstall: the server instance changes across reload"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
run_install_env "STUB_SERVER_UP=1 STUB_INSTANCE_BAD=changed" uninstall
equal "exits 1" "$RC" "1"
check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "plist is back in LaunchAgents" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the job is loaded again" test -f "$STATE/loaded"

begin_case home "unchanged init allows a reload with no instance id (control)"
run_install
before=$(snap "$H")
run_install_env "STUB_SERVER_UP=1 STUB_INSTANCE_BAD=missing"
equal "exits 0" "$RC" "0"
equal "home is unchanged" "$(snap "$H")" "$before"
equal "reload was requested once" "$(count_in 'config reload' "$STATE/rex.log")" "1"

reload_rolled_back "an empty hash after the reload (no config)" "STUB_STATUS_EMPTY_HASH_NTH=2"
reload_rolled_back "a generation past any shell integer" "STUB_STATUS_BIGGEN_NTH=2"

begin_case home "install: an empty hash before the reload, a hash after it: verified (control)"
run_install_env "STUB_SERVER_UP=1 STUB_STATUS_EMPTY_HASH_NTH=1"
equal "exits 0" "$RC" "0"
equal "module link installed" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"

begin_case home "status reads reordered metadata"
run_install
run_install_env "STUB_SERVER_UP=1 STUB_STATUS_FORMAT=reordered" status
equal "exits 0" "$RC" "0"
check "shows the generation and aggregate hash" grep -q -F "config generation 1, aggregate config hash start" "$STATE/out"

# --- 26. another program's save is never undone ------------------------------
# The installer lock keeps other installers out, not an editor. When another program saves a file this run
# changed, the run leaves that save as it is, keeps the backup of the version from before, and fails; it
# only puts back what is still exactly what it wrote. Saves are atomic (a rename), like an editor's.
ALT='x = 1 -- the owner saved this'
ALT_PLIST='<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>mine</string></dict></plist>'
atomic_save() { printf '%s\n' "$2" > "$STATE/save.tmp" && /bin/mv -f "$STATE/save.tmp" "$1"; }
# at_barrier <NAME=value words> <installer args...>: a background run that stops at the stand-in tool barrier.
at_barrier() {
  local extra="$1"; shift
  HANG=1 BG=1 run_install_env "$extra" "$@"
  n=0; while [ ! -f "$STATE/tool_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  check "the run reached the barrier" test -f "$STATE/tool_hang"
}
finish() { wait "$BGPID"; RC=$?; }
one_backup_equal() { equal "$1: one backup" "$(backups "$2")" "1"; check "$1: the backup is the version from before" cmp -s "$(conf_of)/$2".bak-* "$3"; }

begin_case home "install: init.lua saved after this run wrote it: the save stays"
seed_old_install
at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=init.lua"
atomic_save "$(init_of)" "$ALT"
finish
equal "exits 1" "$RC" "1"
equal "init.lua holds the save" "$(cat "$(init_of)")" "$ALT"
one_backup_equal "init.lua" init.lua "$STATE/init.orig"
equal "module link points where it did" "$(readlink "$(conf_of)/pane-theme.lua")" "/somewhere/else/pane-theme.lua"
check "plist is byte-identical again" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the old job is loaded again" test -f "$STATE/loaded"
check "the installer lock is free" lock_free

begin_case home "install: init.lua saved after the check started, before its copy: the save stays"
seed_old_install
# The second copy of the support files into a staged folder is the check after the change.
at_barrier "STUB_HANG_TOOL=cp STUB_HANG_NAME=conf STUB_HANG_NTH=2"
atomic_save "$(init_of)" "$ALT"
finish
equal "exits 1" "$RC" "1"
equal "init.lua holds the save" "$(cat "$(init_of)")" "$ALT"
one_backup_equal "init.lua" init.lua "$STATE/init.orig"
check "the old job is loaded again" test -f "$STATE/loaded"

begin_case home "install: init.lua saved after the plan, before this run wrote it: not overwritten"
seed_old_install
at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=pane-theme.lua"
atomic_save "$(init_of)" "$ALT"
finish
equal "exits 1" "$RC" "1"
equal "init.lua holds the save" "$(cat "$(init_of)")" "$ALT"
equal "module link points where it did" "$(readlink "$(conf_of)/pane-theme.lua")" "/somewhere/else/pane-theme.lua"
check "plist is byte-identical again" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "the old job is loaded" test -f "$STATE/loaded"

begin_case home "install: init.lua saved after its backup, before this run wrote it: not overwritten"
seed_old_install
at_barrier "STUB_HANG_TOOL=cp STUB_HANG_NAME=init.lua.bak-*"
atomic_save "$(init_of)" "$ALT"
finish
equal "exits 1" "$RC" "1"
equal "init.lua holds the save" "$(cat "$(init_of)")" "$ALT"
equal "module link points where it did" "$(readlink "$(conf_of)/pane-theme.lua")" "/somewhere/else/pane-theme.lua"
check "the old job is loaded" test -f "$STATE/loaded"

begin_case home "install: an independent save of the candidate before publication is left intact"
mkdir -p "$(conf_of)"
printf 'x = 4\n' > "$(init_of)"
cp "$(init_of)" "$STATE/init.orig"
printf 'x = 4\n%s\n' "$STANZA" > "$STATE/owner.candidate"
at_barrier "STUB_HANG_TOOL=cp STUB_HANG_NAME=.init.lua.tmp-*"
cp "$STATE/owner.candidate" "$STATE/save.tmp" && /bin/mv -f "$STATE/save.tmp" "$(init_of)"
finish
equal "exits 1" "$RC" "1"
check "the other writer's candidate is not undone" cmp -s "$(init_of)" "$STATE/owner.candidate"
one_backup_equal "init.lua" init.lua "$STATE/init.orig"
check_not "the installer rolled back its own link" test -L "$(conf_of)/pane-theme.lua"

begin_case home "fresh install: init.lua saved after this run created it: the save stays"
at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=init.lua"
atomic_save "$(init_of)" "$ALT"
finish
equal "exits 1" "$RC" "1"
equal "init.lua holds the save" "$(cat "$(init_of)")" "$ALT"
check_not "no module link left" test -L "$(conf_of)/pane-theme.lua"
check_not "no plist left" test -e "$(plist_of)"
check_not "no job left loaded" test -f "$STATE/loaded"

begin_case home "install: init.lua deleted after the plan: not recreated"
seed_old_install
at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=pane-theme.lua"
rm "$(init_of)"
finish
equal "exits 1" "$RC" "1"
check_not "init.lua stays absent" test -e "$(init_of)"
equal "module link restored" "$(readlink "$(conf_of)/pane-theme.lua")" "/somewhere/else/pane-theme.lua"
check "plist is unchanged" cmp -s "$(plist_of)" "$STATE/plist.orig"
equal "watcher not touched" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

begin_case home "install: the plist saved after this run wrote it: kept, never handed to bootstrap"
seed_old_install
at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=local.rex.pane-theme-watch.plist"
atomic_save "$(plist_of)" "$ALT_PLIST"
finish
equal "exits 1" "$RC" "1"
equal "the plist holds the save" "$(cat "$(plist_of)")" "$ALT_PLIST"
one_backup_equal "plist" local.rex.pane-theme-watch.plist "$STATE/plist.orig"
check_not "no job is loaded from the saved plist" test -f "$STATE/loaded"
equal "no plist was handed to bootstrap" "$(cat "$STATE/bootstrap_seen" 2>/dev/null)" ""
check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"

begin_case home "install: a current but unloaded plist is saved over before bootstrap"
run_install
rm "$STATE/loaded" "$STATE/bootstrap_seen"
BG=1 run_install_env "STUB_PRINT_HANG_NTH=2"
n=0; while [ ! -f "$STATE/print_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the run reached the apply query" test -f "$STATE/print_hang"
atomic_save "$(plist_of)" "$ALT_PLIST"
: > "$STATE/print_release"
finish
equal "exits 1" "$RC" "1"
equal "the plist holds the save" "$(cat "$(plist_of)")" "$ALT_PLIST"
equal "no plist was handed to bootstrap" "$(cat "$STATE/bootstrap_seen" 2>/dev/null)" ""

begin_case home "uninstall: plist saved after bootout, before the move: kept with prior bytes"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
rm "$STATE/bootstrap_seen"
BG=1 run_install_env "STUB_BOOTOUT_HANG_NTH=1" uninstall
n=0; while [ ! -f "$STATE/bootout_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the run reached bootout" test -f "$STATE/bootout_hang"
atomic_save "$(plist_of)" "$ALT_PLIST"
finish
equal "exits 1" "$RC" "1"
equal "the plist still holds the save" "$(cat "$(plist_of)")" "$ALT_PLIST"
one_backup_equal "plist" local.rex.pane-theme-watch.plist "$STATE/plist.orig"
check "init.lua is unchanged" cmp -s "$(init_of)" "$STATE/init.orig"
equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
equal "no plist was handed to bootstrap" "$(cat "$STATE/bootstrap_seen" 2>/dev/null)" ""

new_module_occupant() {
  local live
  begin_case home "uninstall: $1 replaces the module link before removal: kept"
  run_install
  live="$(conf_of)/pane-theme.lua"
  cp "$(init_of)" "$STATE/init.orig"
  # The first rename of this name stages the probe; the second publishes live init.lua.
  at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=init.lua STUB_HANG_NTH=2" uninstall
  if [ "$1" = file ]; then
    atomic_save "$live" "$ALT"
  else
    ln -s /somewhere/else/pane-theme.lua "$STATE/new-link" && /bin/mv -f "$STATE/new-link" "$live"
  fi
  finish
  equal "exits 1" "$RC" "1"
  if [ "$1" = file ]; then
    check_not "the occupant remains a regular file" test -L "$live"
    equal "the file still holds the save" "$(cat "$live")" "$ALT"
  else
    equal "the new link target is kept" "$(readlink "$live")" /somewhere/else/pane-theme.lua
  fi
  check "init.lua restored" cmp -s "$(init_of)" "$STATE/init.orig"
}
new_module_occupant file
new_module_occupant link

begin_case home "install: a plist saved during bootout leaves both versions available"
seed_old_install
BG=1 run_install_env "STUB_BOOTOUT_HANG_NTH=1"
n=0; while [ ! -f "$STATE/bootout_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the prior bootout took effect" test -f "$STATE/bootout_hang"
atomic_save "$(plist_of)" "$ALT_PLIST"
finish
equal "exits 1" "$RC" "1"
equal "plist still holds the new save" "$(cat "$(plist_of)")" "$ALT_PLIST"
one_backup_equal "plist" local.rex.pane-theme-watch.plist "$STATE/plist.orig"
equal "no plist was handed to bootstrap" "$(cat "$STATE/bootstrap_seen" 2>/dev/null)" ""
check "init.lua restored" cmp -s "$(init_of)" "$STATE/init.orig"

begin_case home "install: a module replacement during the post check's copy is not evaluated"
seed_old_install
at_barrier "STUB_HANG_TOOL=cp STUB_HANG_NAME=conf STUB_HANG_NTH=2"
cp "$MODULE" "$STATE/module.saved"
printf '\n-- another program saved this file\n' >> "$STATE/module.saved"
cp "$STATE/module.saved" "$STATE/module.tmp" && /bin/mv -f "$STATE/module.tmp" "$(conf_of)/pane-theme.lua"
finish
equal "exits 1" "$RC" "1"
check_not "new module remains a regular file" test -L "$(conf_of)/pane-theme.lua"
check "exact new module bytes remain" cmp -s "$(conf_of)/pane-theme.lua" "$STATE/module.saved"
check "init.lua restored" cmp -s "$(init_of)" "$STATE/init.orig"
check "prior plist restored" cmp -s "$(plist_of)" "$STATE/plist.orig"
equal "only the preflight config was evaluated" "$(count_in '^check REX_CONFIG=' "$STATE/rex.log")" "1"
equal "do not bootstrap again on the changed module" "$(log_calls '^bootstrap')" "1"
check_not "do not leave either watcher running" test -f "$STATE/loaded"

begin_case home "uninstall: a new plist appears after the old one was moved aside: both kept"
run_install
cp "$(plist_of)" "$STATE/plist.orig"
rm -f "$STATE/bootstrap_n"
at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=local.rex.pane-theme-watch.plist.bak-* STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1" uninstall
atomic_save "$(plist_of)" "$ALT_PLIST"
finish
equal "exits 1" "$RC" "1"
equal "the new plist is kept" "$(cat "$(plist_of)")" "$ALT_PLIST"
one_backup_equal "plist" local.rex.pane-theme-watch.plist "$STATE/plist.orig"
check_not "no job is loaded from the new plist" test -f "$STATE/bootstrap_n"

begin_case home "uninstall: a file appears where the module link was removed: kept"
run_install
cp "$(init_of)" "$STATE/init.orig"
at_barrier "STUB_HANG_TOOL=rm STUB_HANG_NAME=pane-theme.lua STUB_SERVER_UP=1 STUB_RELOAD_FAIL=1" uninstall
printf 'mine\n' > "$(conf_of)/pane-theme.lua"
finish
equal "exits 1" "$RC" "1"
check_not "it is not replaced by a link" test -L "$(conf_of)/pane-theme.lua"
equal "the file is kept" "$(cat "$(conf_of)/pane-theme.lua")" "mine"
check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"

# --- 27. a failure while checking after the change rolls back -----------------
# Staging can fail after the change too (a copy, removing an earlier copy); that must reach the rollback like
# any other failed step, never end the run with the change half made.
# post_stage_fails <command> <tool> <name> <nth>: the Nth such call (the check after the change) fails.
post_stage_fails() {
  begin_case home "$1: the check after the change cannot $2 its staged copy: rolled back"
  if [ "$1" = install ]; then
    seed_old_install
    HANG=1 run_install_env "STUB_FAIL_TOOL=$2 STUB_FAIL_NAME=$3 STUB_FAIL_NTH=$4"
    equal "exits 1" "$RC" "1"
    assert_seed_restored
  else
    run_install
    cp "$(init_of)" "$STATE/init.orig"
    cp "$(plist_of)" "$STATE/plist.orig"
    HANG=1 run_install_env "STUB_FAIL_TOOL=$2 STUB_FAIL_NAME=$3 STUB_FAIL_NTH=$4" uninstall
    equal "exits 1" "$RC" "1"
    check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
    equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
    check "plist is back in LaunchAgents" cmp -s "$(plist_of)" "$STATE/plist.orig"
    check "the job is loaded again" test -f "$STATE/loaded"
  fi
  if [ "$2" = rm ]; then
    check "reports the shared staging error" grep -q -F 'cannot remove the previous staged copy' "$STATE/out"
    check_not "rollback strips the preflight wording" grep -q -F "$REFUSAL_MESSAGE" "$STATE/out"
  fi
  check "the installer lock is free" lock_free
}
post_stage_fails install cp conf 2
post_stage_fails uninstall cp conf 2
post_stage_fails install rm conf 2
post_stage_fails uninstall rm conf 2
post_stage_fails install cp init.lua 2
post_stage_fails uninstall cp init.lua 2

begin_case home "install: cannot copy the preflight init.lua: no live mutation"
seed_old_install
before=$(snap "$H")
HANG=1 run_install_env "STUB_FAIL_TOOL=cp STUB_FAIL_NAME=init.lua"
equal "exits 1" "$RC" "1"
equal "home is unchanged" "$(snap "$H")" "$before"
equal "no watcher change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

begin_case home "install: cannot measure the fresh support copy: rollback"
seed_old_install
HANG=1 run_install_env "STUB_STAT_FAIL=post"
equal "exits 1" "$RC" "1"
assert_seed_restored

check_nested_stage_cleanup() {
  local before
  begin_case home "install: nested non-searchable folders left by check $1 are removed"
  before=$(find "$SANDBOX" -maxdepth 1 -name 'rex-kit-stage-*' -print | LC_ALL=C sort)
  run_install_env "STUB_RESTRICT_STAGE_NTH=$1"
  equal "exits 0" "$RC" "0"
  check "installed config has its stanza" grep -qF -- "$BEGIN_LINE" "$(init_of)"
  check "watcher remains loaded" test -f "$STATE/loaded"
  equal "no new scratch left" "$(find "$SANDBOX" -maxdepth 1 -name 'rex-kit-stage-*' -print | LC_ALL=C sort)" "$before"
  check_not "never wrote the fixture into the live config" test -e "$(conf_of)/stage-fixture"
}
check_nested_stage_cleanup 1
check_nested_stage_cleanup 2

# The check after the change takes fresh copies of the config folder: a helper that init.lua requires, saved
# broken by another program meanwhile, fails it, and the run rolls back its own change only.
if need_real "a helper saved broken during the run"; then
  begin_case home "install: a helper saved broken after the change: rolled back, the helper kept"
  seed_old_install
  printf 'return true\n' > "$(conf_of)/my-helper.lua"
  printf '%s\n' 'require("rex-workspaces").setup{}' 'require("my-helper")' 'require("pane-theme").setup{}' > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=init.lua"
  atomic_save "$(conf_of)/my-helper.lua" 'error("helper broken")'
  finish
  equal "exits 1" "$RC" "1"
  check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
  equal "the helper keeps the other program's save" "$(cat "$(conf_of)/my-helper.lua")" 'error("helper broken")'
  equal "module link points where it did" "$(readlink "$(conf_of)/pane-theme.lua")" "/somewhere/else/pane-theme.lua"

  begin_case home "uninstall: a helper saved broken after the change: rolled back, the helper kept"
  run_install
  printf 'return true\n' > "$(conf_of)/my-helper.lua"
  printf '%s\n' 'require("my-helper")' "$STANZA" > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=local.rex.pane-theme-watch.plist.bak-*" uninstall
  atomic_save "$(conf_of)/my-helper.lua" 'error("helper broken")'
  finish
  equal "exits 1" "$RC" "1"
  check "init.lua is byte-identical again" cmp -s "$(init_of)" "$STATE/init.orig"
  equal "the helper keeps the other program's save" "$(cat "$(conf_of)/my-helper.lua")" 'error("helper broken")'
  equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "the job is loaded again" test -f "$STATE/loaded"
fi

begin_case home "install: a link that appears in the config folder after the change: rolled back, the link kept"
seed_old_install
at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=init.lua"
ln -s /somewhere/outside "$(conf_of)/new-link"
finish
equal "exits 1" "$RC" "1"
assert_seed_restored
equal "the new link is kept" "$(readlink "$(conf_of)/new-link")" "/somewhere/outside"

# --- 28. launchd observation during the transaction ---------------------------------------------------------
begin_case home "uninstall: print fails while bootout is draining"
run_install
cp "$(init_of)" "$STATE/init.orig"
cp "$(plist_of)" "$STATE/plist.orig"
: > "$STATE/launchctl.log"
run_install_env "STUB_BOOTOUT_SLOW=30 STUB_PRINT_FAULT=draining REX_KIT_BOOTOUT_WAIT=1" uninstall
equal "exits 1" "$RC" "1"
check "drain is unresolved" test -f "$STATE/draining"
check "plist is unchanged" cmp -s "$(plist_of)" "$STATE/plist.orig"
check "init.lua is unchanged" cmp -s "$(init_of)" "$STATE/init.orig"
equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
equal "no second bootout or bootstrap while unknown" "$(log_calls '^(bootout|bootstrap)')" "1"

begin_case home "uninstall: a transient print failure is followed by confirmed absence"
run_install
run_install_env "STUB_BOOTOUT_SLOW=3 STUB_PRINT_FAULT=once-draining REX_KIT_BOOTOUT_WAIT=1" uninstall
equal "exits 0" "$RC" "0"
check "a query really failed" test -f "$STATE/print_fault"
check_not "job has finished draining" test -f "$STATE/draining"
check_not "job is absent" test -f "$STATE/loaded"
check_not "plist was moved" test -e "$(plist_of)"

begin_case home "uninstall: bootout returns an error but actually drains the job"
run_install
run_install_env "STUB_BOOTOUT_SLOW=2 STUB_BOOTOUT_RC=5 REX_KIT_BOOTOUT_WAIT=1" uninstall
equal "exits 0 after confirmed absence" "$RC" "0"
check_not "job is not loaded" test -f "$STATE/loaded"
check_not "plist was moved" test -e "$(plist_of)"
check_not "module link was removed" test -L "$(conf_of)/pane-theme.lua"

begin_case home "install: bootout returns an error but actually drains the prior job"
seed_old_install
run_install_env "STUB_BOOTOUT_SLOW=2 STUB_BOOTOUT_RC=5 REX_KIT_BOOTOUT_WAIT=1"
equal "exits 0 after confirmed absence" "$RC" "0"
check "replacement job is loaded" test -f "$STATE/loaded"
check_not "prior job is no longer draining" test -f "$STATE/draining"
equal "bootstrapped the replacement" "$(log_calls '^bootstrap')" "1"

unknown_watcher() {
  local before
  begin_case home "$1: cannot observe the initial watcher state"
  seed_old_install
  before=$(snap "$H")
  run_install_env "STUB_PRINT_FAULT=always" "$1"
  equal "exits 1 before mutation" "$RC" "1"
  equal "home unchanged" "$(snap "$H")" "$before"
  equal "no watcher change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
}
unknown_watcher install
unknown_watcher uninstall

begin_case home "uninstall: locate the status query immediately before bootout (control)"
run_install
: > "$STATE/launchctl.log"
run_install uninstall
equal "control exits 0" "$RC" "0"
stop_query=$(LC_ALL=C awk '/^bootout / { print n; exit } /^print / { ++n }' "$STATE/launchctl.log")
check "a query preceded the bootout" test "${stop_query:-0}" -gt 0

begin_case home "uninstall: TERM during the final job query, before bootout"
run_install
: > "$STATE/launchctl.log"
BG=1 run_install_env "STUB_PRINT_HANG_NTH=$stop_query REX_KIT_BOOTOUT_WAIT=1" uninstall
n=0; while [ ! -f "$STATE/print_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the last query reached its barrier" test -f "$STATE/print_hang"
kill -TERM "$BGPID"
: > "$STATE/print_release"
wait "$BGPID"; RC=$?
equal "interrupted before bootout" "$RC" "130"
equal "no drain was polled" "$(log_calls '^print')" "$stop_query"
equal "no job mutation after interrupt" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
check "original job remains loaded" test -f "$STATE/loaded"

begin_case home "uninstall rollback: successful bootstrap exit without a registered prior job"
run_install
: > "$STATE/launchctl.log"
run_install_env "STUB_CHECK_FAIL_NTH=4 STUB_BOOTSTRAP_VANISH_NTH=2" uninstall
equal "exits 1" "$RC" "1"
equal "previous bootstrap attempted once" "$(log_calls '^bootstrap')" "1"
check "rollback explicitly queried the watcher after bootstrap" grep -q '^print ' <(LC_ALL=C awk 'seen; /^bootstrap / { seen=1 }' "$STATE/launchctl.log")
check_not "watcher was not confirmed loaded" test -f "$STATE/loaded"
check "prior plist is back" test -f "$(plist_of)"

# --- 29. dependency scan outcomes ---------------------------------------------------------------------------
unreadable_dependency() {
  local before
  begin_case home "uninstall: dependency scan failure ($1) is not a negative result"
  run_install
  if [ "$1" = init ]; then
    printf '%s\n' 'local function deferred() return require("pane-theme") end' >> "$(init_of)"
  else
    printf '%s\n' 'local function deferred() return require("pane-theme") end' > "$(conf_of)/lazy.lua"
  fi
  printf '%s\n' 'return true' > "$(conf_of)/plain.lua"
  before=$(snap "$H")
  : > "$STATE/launchctl.log"
  HANG=1 run_install_env "STUB_REF_SCAN=$1" uninstall
  equal "exits 1" "$RC" "1"
  equal "home unchanged" "$(snap "$H")" "$before"
  equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "watcher remains loaded" test -f "$STATE/loaded"
  equal "no watcher mutation" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
}
unreadable_dependency init
unreadable_dependency helper
unreadable_dependency partial
unreadable_dependency enumeration

begin_case home "uninstall: multiple helper files with no references (control)"
run_install
printf '%s\n' 'return true' > "$(conf_of)/plain.lua"
printf '%s\n' 'package.path = package.path .. ";./?.lua"' > "$(conf_of)/path.lua"
run_install uninstall
equal "exits 0" "$RC" "0"
check_not "watcher removed" test -f "$STATE/loaded"
check_not "link removed" test -L "$(conf_of)/pane-theme.lua"
check "unowned helpers remain" test -f "$(conf_of)/plain.lua" -a -f "$(conf_of)/path.lua"

# --- 30. one plan snapshot of init.lua; a linked init.lua the run leaves alone ---------------------------------
# Every plan decision and candidate comes from the one copy of init.lua the run takes when it plans. A run that
# does not change init.lua only needs it to be, at the end, what that plan saw: the same regular file or the same
# link (and target bytes). A link is never written through or replaced: a plan that would change it is refused.
# link_init <abs|rel>: moves init.lua to $H/dotfiles/init.lua and leaves a link to it in its place.
link_init() {
  mkdir -p "$H/dotfiles" && /bin/mv "$(init_of)" "$H/dotfiles/init.lua" || return 1
  if [ "$1" = rel ]; then ln -s ../../dotfiles/init.lua "$(init_of)"; else ln -s "$H/dotfiles/init.lua" "$(init_of)"; fi
}
# init_link_kept <abs|rel> <file with the bytes the target must hold>
init_link_kept() {
  local want="$H/dotfiles/init.lua"
  [ "$1" = rel ] && want=../../dotfiles/init.lua
  equal "init.lua is still the same link" "$(readlink "$(init_of)")" "$want"
  check "the link's target keeps its bytes" cmp -s "$H/dotfiles/init.lua" "$2"
  equal "no init.lua backup" "$(backups init.lua)" "0"
}
FOREIGN_LINE='local pt = require("pane-theme") pt.setup{}'

for kind in abs rel; do
  begin_case home "install again over a linked init.lua ($kind) that has the stanza: left alone"
  run_install
  link_init "$kind"
  cp "$H/dotfiles/init.lua" "$STATE/init.orig"
  : > "$STATE/launchctl.log"
  run_install
  equal "exits 0" "$RC" "0"
  init_link_kept "$kind" "$STATE/init.orig"
  equal "the watcher is not stopped or started again" "$(log_calls '^(bootout|bootstrap)')" "0"
  check "the watcher is restarted on the module" grep -q '^kickstart -k' "$STATE/launchctl.log"

  begin_case home "uninstall with a linked init.lua ($kind) without the stanza: the watcher goes, the link stays"
  run_install
  printf 'x = 1\n' > "$(init_of)"
  link_init "$kind"
  cp "$H/dotfiles/init.lua" "$STATE/init.orig"
  : > "$STATE/launchctl.log"
  run_install uninstall
  equal "exits 0" "$RC" "0"
  init_link_kept "$kind" "$STATE/init.orig"
  check_not "the watcher is unloaded" test -f "$STATE/loaded"
  check_not "its plist is moved away" test -e "$(plist_of)"
  check_not "the module link is removed" test -L "$(conf_of)/pane-theme.lua"
  equal "no watcher is started again" "$(log_calls '^bootstrap')" "0"

  begin_case home "install: a linked init.lua ($kind) that needs the stanza is refused before any change"
  mkdir -p "$(conf_of)"
  printf 'x = 1\n' > "$(init_of)"
  link_init "$kind"
  before=$(snap "$H")
  run_install
  equal "exits 1" "$RC" "1"
  equal "home unchanged" "$(snap "$H")" "$before"
  equal "no watcher change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

  begin_case home "uninstall: a linked init.lua ($kind) with the stanza is refused before any change"
  run_install
  link_init "$kind"
  before=$(snap "$H")
  : > "$STATE/launchctl.log"
  run_install uninstall
  equal "exits 1" "$RC" "1"
  equal "home unchanged" "$(snap "$H")" "$before"
  equal "no watcher change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"
done

begin_case home "install over a linked init.lua that loads the module through its own lines: left alone"
mkdir -p "$(conf_of)"
printf '%s\n' "$FOREIGN_LINE" > "$(init_of)"
link_init abs
cp "$H/dotfiles/init.lua" "$STATE/init.orig"
run_install
equal "exits 0" "$RC" "0"
init_link_kept abs "$STATE/init.orig"
equal "module linked" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "the watcher is loaded" test -f "$STATE/loaded"

begin_case home "uninstall with a linked init.lua that loads the module through its own lines: all kept"
run_install
printf '%s\n' "$FOREIGN_LINE" > "$(init_of)"
link_init abs
cp "$H/dotfiles/init.lua" "$STATE/init.orig"
: > "$STATE/launchctl.log"
run_install uninstall
equal "exits 0" "$RC" "0"
init_link_kept abs "$STATE/init.orig"
equal "module link kept" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
check "the watcher stays loaded" test -f "$STATE/loaded"
equal "no watcher change" "$(log_calls '^(bootout|bootstrap)')" "0"

# linked_init_changes <command> <retarget|occupant|saved>: init.lua is a link the run leaves alone; another program
# changes it while the check after the change copies the config. The run fails and leaves that change.
linked_init_changes() {
  begin_case home "$1 with a linked init.lua it leaves alone: $2 during the final check: kept"
  run_install
  [ "$1" = uninstall ] && printf 'x = 1\n' > "$(init_of)"
  link_init abs
  cp "$H/dotfiles/init.lua" "$STATE/init.orig"
  cp "$(plist_of)" "$STATE/plist.orig"
  # The second copy of the support files into a staged folder is the check after the change.
  at_barrier "STUB_HANG_TOOL=cp STUB_HANG_NAME=conf STUB_HANG_NTH=2" "$1"
  case "$2" in
    retarget) cp "$H/dotfiles/init.lua" "$H/dotfiles/other.lua"
              ln -s "$H/dotfiles/other.lua" "$STATE/new-link" && /bin/mv -f "$STATE/new-link" "$(init_of)" ;;
    occupant) cp "$H/dotfiles/init.lua" "$STATE/save.tmp" && /bin/mv -f "$STATE/save.tmp" "$(init_of)" ;;
    saved) atomic_save "$H/dotfiles/init.lua" "$ALT" ;;
  esac
  finish
  equal "exits 1" "$RC" "1"
  case "$2" in
    retarget) equal "the new link is kept" "$(readlink "$(init_of)")" "$H/dotfiles/other.lua"
              check "the old target is unchanged" cmp -s "$H/dotfiles/init.lua" "$STATE/init.orig" ;;
    occupant) check_not "the regular file is kept" test -L "$(init_of)"
              check "with its bytes" cmp -s "$(init_of)" "$STATE/init.orig" ;;
    saved) equal "the link is kept" "$(readlink "$(init_of)")" "$H/dotfiles/init.lua"
           equal "the target keeps the save" "$(cat "$H/dotfiles/init.lua")" "$ALT" ;;
  esac
  equal "no init.lua backup" "$(backups init.lua)" "0"
  check "plist is in place" cmp -s "$(plist_of)" "$STATE/plist.orig"
  equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
  check "the watcher is loaded" test -f "$STATE/loaded"
}
linked_init_changes install retarget
linked_init_changes install occupant
linked_init_changes install saved
linked_init_changes uninstall retarget
linked_init_changes uninstall occupant

# plan_source <command> <description> <init.lua before> <init.lua after>: another program saves init.lua right
# after the run copies it for its plan, then puts it back (an undo and a save) while the run waits on launchd.
# The result comes from the plan's copy alone: the reverted text is never published.
plan_source() {
  begin_case home "$1, plan from one copy of init.lua: a save reverted during planning ($2)"
  if [ "$1" = uninstall ]; then run_install; else mkdir -p "$(conf_of)"; fi
  printf '%s' "$3" > "$(init_of)"
  cp "$(init_of)" "$STATE/init.orig"
  printf '%sREVERTED_EDIT = 1\n' "$3" > "$STATE/init.alt"
  printf '%s' "$4" > "$STATE/init.want"
  HANG=1 BG=1 run_install_env "STUB_HANG_TOOL=cp STUB_HANG_NAME=init.plan STUB_PRINT_HANG_NTH=1" "$1"
  n=0; while [ ! -f "$STATE/tool_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  check "the run reached the plan copy" test -f "$STATE/tool_hang"
  cp "$STATE/init.alt" "$STATE/save.tmp" && /bin/mv -f "$STATE/save.tmp" "$(init_of)"
  n=0; while [ ! -f "$STATE/print_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  check "the run reached the first job query" test -f "$STATE/print_hang"
  [ "${5:-}" = keep-save ] || { cp "$STATE/init.orig" "$STATE/save.tmp" && /bin/mv -f "$STATE/save.tmp" "$(init_of)"; }
  : > "$STATE/print_release"
  finish
  if [ "${5:-}" = keep-save ]; then
    equal "exits 1" "$RC" "1"
    check "init.lua keeps the save" cmp -s "$(init_of)" "$STATE/init.alt"
    equal "no init.lua backup" "$(backups init.lua)" "0"
    if [ "$1" = uninstall ]; then
      check "the watcher is loaded again" test -f "$STATE/loaded"
      equal "module link is back" "$(readlink "$(conf_of)/pane-theme.lua")" "$MODULE"
    else
      check_not "no watcher left" test -f "$STATE/loaded"
      check_not "no module link left" test -L "$(conf_of)/pane-theme.lua"
    fi
    return 0
  fi
  equal "exits 0" "$RC" "0"
  check "init.lua is the plan's result, bytes exact" cmp -s "$(init_of)" "$STATE/init.want"
  if cmp -s "$STATE/init.want" "$STATE/init.orig"; then
    equal "no init.lua backup" "$(backups init.lua)" "0"
  else
    one_backup_equal "init.lua" init.lua "$STATE/init.orig"
  fi
  if [ "$1" = uninstall ]; then
    check_not "the watcher is unloaded" test -f "$STATE/loaded"
  else
    check "the watcher is loaded" test -f "$STATE/loaded"
  fi
}
plan_source install convert "x = 1
$LEGACY_LINE
" "x = 1
$STANZA
"
plan_source install append "x = 1
" "x = 1
$STANZA
"
plan_source install upgrade "x = 1
$OLD_STANZA
" "x = 1
$STANZA
"
plan_source install unchanged "x = 1
$STANZA
" "x = 1
$STANZA
"
plan_source install foreign "$FOREIGN_LINE
" "$FOREIGN_LINE
"
plan_source uninstall strip "x = 1
$STANZA
" "x = 1
"
plan_source uninstall unchanged "x = 1
" "x = 1
"
# Controls: a save that is not reverted is never overwritten.
plan_source install "control, save kept" "x = 1
$LEGACY_LINE
" "" keep-save
plan_source uninstall "control, save kept" "x = 1
$STANZA
" "" keep-save

begin_case home "fresh install: init.lua appears while the plan is checked: kept, not overwritten"
mkdir -p "$(conf_of)"
BG=1 run_install_env "STUB_CHECK_HANG_NTH=1"
n=0; while [ ! -f "$STATE/check_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the run reached the plan check" test -f "$STATE/check_hang"
atomic_save "$(init_of)" "$ALT"
: > "$STATE/check_release"
finish
equal "exits 1" "$RC" "1"
equal "init.lua keeps the new file" "$(cat "$(init_of)")" "$ALT"
equal "no init.lua backup" "$(backups init.lua)" "0"
check_not "no module link left" test -L "$(conf_of)/pane-theme.lua"
check_not "no watcher left" test -f "$STATE/loaded"

# A regular module file the install replaced with its link: the rollback puts the old copy back only while
# the link is still the one this run made, and the backup always holds the planned bytes. (The signal
# controls are module_file_signal_after in section 17.)
# module_file_case <description> <barrier NAME=value words, or empty>: install over a module file whose
# bootstrap fails, so the rollback runs; with a barrier, another program saves the file there meanwhile.
module_file_case() {
  begin_case home "install over a module file, rollback: $1"
  mkdir -p "$(conf_of)"
  printf 'old module body\n' > "$(conf_of)/pane-theme.lua"
  cp "$(conf_of)/pane-theme.lua" "$STATE/module.orig"
  if [ -z "$2" ]; then
    run_install_env "STUB_BOOTSTRAP_FAIL=1"
  else
    at_barrier "$2 STUB_BOOTSTRAP_FAIL=1"
    atomic_save "$(conf_of)/pane-theme.lua" "$ALT"
    finish
  fi
  equal "exits 1" "$RC" "1"
  check_not "the module path is not a link" test -L "$(conf_of)/pane-theme.lua"
  check_not "no new watcher left" test -f "$STATE/loaded"
}
module_file_case "the old copy is put back (control)" ""
equal "the module file has its old body" "$(cat "$(conf_of)/pane-theme.lua")" "old module body"
equal "no backup left" "$(backups pane-theme.lua)" "0"
module_file_case "a save while the old copy is being restored is kept" "STUB_HANG_TOOL=cp STUB_HANG_NAME=.pane-theme.lua.tmp-*"
equal "the module file keeps the save" "$(cat "$(conf_of)/pane-theme.lua")" "$ALT"
one_backup_equal "module" pane-theme.lua "$STATE/module.orig"
module_file_case "a save after the plan, before the backup, is kept" "STUB_HANG_TOOL=cp STUB_HANG_NAME=module.plan"
equal "the module file keeps the save" "$(cat "$(conf_of)/pane-theme.lua")" "$ALT"
equal "no backup of the save" "$(backups pane-theme.lua)" "0"
module_file_case "a save after the backup, before the link, is kept" "STUB_HANG_TOOL=cp STUB_HANG_NAME=pane-theme.lua.bak-*"
equal "the module file keeps the save" "$(cat "$(conf_of)/pane-theme.lua")" "$ALT"
one_backup_equal "module" pane-theme.lua "$STATE/module.orig"

# The rollback's outcome (complete, or incomplete with what is left named) is its ROLLBACK_BAD state, read from
# the trace together with the files and the job.
begin_case home "rollback outcome: a clean rollback is complete"
seed_old_install
TRACE=1 run_install_env "STUB_CHECK_FAIL_NTH=2"
equal "exits 1" "$RC" "1"
check "the rollback ran" rollback_ran
check_not "the rollback is complete" rollback_incomplete
assert_seed_restored

begin_case home "rollback outcome: a kept save makes it incomplete"
seed_old_install
TRACE=1 at_barrier "STUB_HANG_TOOL=mv STUB_HANG_NAME=init.lua"
atomic_save "$(init_of)" "$ALT"
finish
equal "exits 1" "$RC" "1"
check "the rollback is incomplete" rollback_incomplete
equal "init.lua holds the save" "$(cat "$(init_of)")" "$ALT"
one_backup_equal "init.lua" init.lua "$STATE/init.orig"
check "the old job is loaded again" test -f "$STATE/loaded"

begin_case home "rollback outcome: an undo that fails makes it incomplete"
TRACE=1 HANG=1 run_install_env "STUB_BOOTSTRAP_FAIL=1 STUB_FAIL_TOOL=rm STUB_FAIL_NAME=init.lua"
equal "exits 1" "$RC" "1"
check "the rollback is incomplete" rollback_incomplete
check "the new init.lua is left" test -f "$(init_of)"
check_not "no new watcher running" test -f "$STATE/loaded"

# An uninstall that has changed nothing yet (no stanza, no watcher) refuses when the module link changes after
# the plan: there is nothing to put back, so no rollback runs.
begin_case home "uninstall: the module link changes before anything was changed: refused, no rollback"
run_install
printf 'x = 1\n' > "$(init_of)"
cp "$(init_of)" "$STATE/init.orig"
rm -f "$(plist_of)" "$STATE/loaded" "$STATE/check_n"
: > "$STATE/launchctl.log"
TRACE=1 BG=1 run_install_env "STUB_CHECK_HANG_NTH=1" uninstall
n=0; while [ ! -f "$STATE/check_hang" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
check "the run reached the plan check" test -f "$STATE/check_hang"
ln -s /somewhere/else/pane-theme.lua "$STATE/new-link" && /bin/mv -f "$STATE/new-link" "$(conf_of)/pane-theme.lua"
: > "$STATE/check_release"
finish
equal "exits 1" "$RC" "1"
check_not "no rollback ran" rollback_ran
equal "the new link is kept" "$(readlink "$(conf_of)/pane-theme.lua")" /somewhere/else/pane-theme.lua
check "init.lua unchanged" cmp -s "$(init_of)" "$STATE/init.orig"
equal "no watcher change" "$(log_calls '^(bootout|bootstrap|kickstart)')" "0"

# --- 13. bad arguments -------------------------------------------------------------------------------------
begin_case home "bad arguments"
run_install --nonsense
equal "unknown option exits 2" "$RC" "2"
run_install status --dry-run
equal "status --dry-run exits 2" "$RC" "2"
run_install uninstall --with-rex-workspaces
equal "uninstall --with-rex-workspaces exits 2" "$RC" "2"
run_install --help
equal "--help exits 0" "$RC" "0"

# --- 13b. the caller's locale never changes what the installer decides -------------------------------
# Under en_US.UTF-8 a bracket class or range reads the text differently from the C locale (for
# example [:alnum:] takes a letter with an accent as an identifier character). Lua 5.1 names are
# ASCII, so every check must give the C answer. The text after "pane-theme" below is a UTF-8 e-acute.
begin_case home "locale: status reads init.lua the same under C and en_US.UTF-8"
mkdir -p "$(conf_of)"
printf -- '-- pane-theme\303\251\n' > "$(init_of)"
run_install_env "LC_ALL=C" status
equal "status under C exits 0" "$RC" "0"
cp "$STATE/out" "$STATE/out.c"
run_install_env "LC_ALL=en_US.UTF-8" status
equal "status under en_US.UTF-8 exits 0" "$RC" "0"
check "status gives the same answer under both locales" cmp -s "$STATE/out" "$STATE/out.c"
printf -- '-- unrelated\n' > "$(init_of)"
run_install_env "LC_ALL=C" status
check_not "negative control: status notices what init.lua says" cmp -s "$STATE/out" "$STATE/out.c"

# --- 14. repository hygiene -----------------------------------------------
begin_case home "repo hygiene"
for f in pane-themes.json lua/pane-themes.json pane-themes.json.lock pane-themes.json.corrupt-20261212-010203 \
    pane-themes.json.tmp.123.1700000000.4567 pane-themes.d/panes/b1 \
    lua/pane-themes.d/favorites/rex%3At1 pane-themes.d.migrating-123.1700000000.4567/panes/b1; do
  check ".gitignore covers $f" git -C "$REPO" check-ignore -q "$f"
done
check_not "README no longer says every action takes theme" grep -q -F "Each action also takes a" "$REPO/README.md"
check "README names the action that takes no theme" grep -q -F "pane_theme_watch_restart" "$REPO/README.md"

# --- 15. run.sh and the live smoke ------------------------------------------------------------------------
begin_case home "module_check: the live smoke is off by default"
if need_real "module_check"; then
  mkdir -p "$SANDBOX/tmp/c$CASE_N" "$H/.config/rex"
  printf '%s' '{"favorites":[]}' > "$H/.config/rex/pane-themes.json"
  smoke() {  # smoke [NAME=value ...]: module_check.sh against the stand-in rex
    local tmp="$SANDBOX/tmp/c$CASE_N"
    mkdir -p "$tmp" || exit 1
    env -u REX_CONFIG -u XDG_CONFIG_HOME -u REX_PANE_THEME_STORE -u REX_KIT_LIVE_SMOKE \
      HOME="$H" TMPDIR="$tmp" STUB_STATE="$STATE" STUB_SANDBOX="$SANDBOX" STUB_REAL_REX="$REAL_REX" STUB_SERVER_UP=1 \
      "$@" REX_BIN="$SANDBOX/bin/rex" /bin/bash "$REPO/test/module_check.sh" > "$STATE/out" 2>&1 &
    BGPID=$!
    if [ "${BG:-0}" = 1 ]; then return 0; fi
    wait "$BGPID"
    RC=$?
  }
  smoke_reset() {
    grep -q -x -F -- "--autostart=false do -s SESSION-FULL-ID-1 -b ${1:-block:B1} pane_theme theme=default --json" "$STATE/rex.log"
  }
  smoke_cleaned() {
    check "the pane was reset" smoke_reset "$@"
    check "listed sessions by full id" grep -q -F 'ls -q --short=false' "$STATE/rex.log"
    check "session was created" test -f "$STATE/sessions_n"
    check_not "no session left" test -s "$STATE/sessions"
  }
  smoke
  equal "exits 0" "$RC" "0"
  check "says the smoke needs REX_KIT_LIVE_SMOKE=1" grep -q -F "REX_KIT_LIVE_SMOKE=1" "$STATE/out"
  check_not "no session was created" grep -q -E '^(new|--autostart=false new)' "$STATE/rex.log"
  check_not "no server query or action either" grep -q -E '(^| )(do|kill|ls) ' "$STATE/rex.log"

  begin_case home "module_check: healthy Set and Reset with a populated store"
  store="$H/.config/rex/pane-themes.d"
  mkdir -p "$store/panes" "$store/favorites"
  printf 'rex:unrelated\n' > "$store/panes/another-block"
  printf '12345\n' > "$store/favorites/rex%3Aunrelated"
  cp -R "$store" "$STATE/store.before" || exit 1
  smoke REX_KIT_LIVE_SMOKE=1 USER=store
  equal "exits 0" "$RC" "0"
  smoke_cleaned
  check "unrelated entries kept, no fixture entry added" diff -r "$STATE/store.before" "$store"

  begin_case home "module_check: a failing kill is a failure, and the id is still cleaned up"
  mkdir -p "$SANDBOX/tmp/c$CASE_N" "$H/.config/rex"
  printf '%s' '{"favorites":[]}' > "$H/.config/rex/pane-themes.json"
  smoke REX_KIT_LIVE_SMOKE=1 STUB_KILL_FAIL=1
  equal "exits 1" "$RC" "1"
  check "reports the leftover session" grep -q -F "SESSION-FULL-ID-1" "$STATE/out"
  check "tried the kill more than once (second try from the exit trap)" test "$(count_in '^(--autostart=false )?kill ' "$STATE/rex.log")" -ge 2

  begin_case home "module_check: a failed listing is not proof of deletion"
  mkdir -p "$SANDBOX/tmp/c$CASE_N" "$H/.config/rex"
  printf '%s' '{"favorites":[]}' > "$H/.config/rex/pane-themes.json"
  smoke REX_KIT_LIVE_SMOKE=1 STUB_LS_FAIL=1
  equal "exits 1" "$RC" "1"
  check "says the listing failed" grep -q -F "listing" "$STATE/out"

  begin_case home "module_check: a failing action is a failure"
  mkdir -p "$SANDBOX/tmp/c$CASE_N" "$H/.config/rex"
  smoke REX_KIT_LIVE_SMOKE=1 STUB_DO_FAIL=1
  equal "exits 1" "$RC" "1"

  begin_case home "module_check: Reset reporting forgotten but leaving an entry fails"
  smoke REX_KIT_LIVE_SMOKE=1 STUB_STORE_MODE=leftover
  equal "exits 1" "$RC" "1"
  smoke_cleaned
  check "Reset left the encoded fixture entry" test -f "$H/.config/rex/pane-themes.d/panes/block%3A%421"

  for mode in lying wrong no-newline two-newlines unreadable; do
    begin_case home "module_check: Set reporting remembered with $mode storage fails"
    smoke REX_KIT_LIVE_SMOKE=1 "STUB_STORE_MODE=$mode"
    equal "intermediate persistence failure exits 1" "$RC" "1"
    smoke_cleaned
    check_not "Reset left no fixture entry" test -e "$H/.config/rex/pane-themes.d/panes/block%3A%421"
  done

  begin_case home "module_check: a pre-existing block entry is not overwritten or reset"
  entry="$H/.config/rex/pane-themes.d/panes/block%3A%421"
  mkdir -p "${entry%/*}"
  printf 'rex:original\n' > "$entry"
  cp "$entry" "$STATE/entry.before" || exit 1
  smoke REX_KIT_LIVE_SMOKE=1
  equal "collision exits 1" "$RC" "1"
  check "the existing entry is unchanged" cmp -s "$entry" "$STATE/entry.before"
  check_not "no Set or Reset was requested" grep -q -F 'do -s SESSION-FULL-ID-1' "$STATE/rex.log"
  check "session was created" test -f "$STATE/sessions_n"
  check "listed sessions by full id" grep -q -F 'ls -q --short=false' "$STATE/rex.log"
  check_not "no session left" test -s "$STATE/sessions"

  begin_case home "module_check: a store that cannot be read before the smoke fails it"
  mkdir -p "$SANDBOX/tmp/c$CASE_N" "$H/.config/rex/pane-themes.d/panes"
  : > "$H/.config/rex/pane-themes.d/panes/unreadable"; chmod 000 "$H/.config/rex/pane-themes.d/panes/unreadable"
  smoke REX_KIT_LIVE_SMOKE=1
  equal "exits 1" "$RC" "1"
  check_not "no session was created with an unreadable store" test -e "$STATE/sessions_n"
  chmod 644 "$H/.config/rex/pane-themes.d/panes/unreadable"

  begin_case home "module_check: a store that cannot be read after the smoke fails it"
  mkdir -p "$SANDBOX/tmp/c$CASE_N"
  smoke REX_KIT_LIVE_SMOKE=1 STUB_STORE_UNREADABLE=1
  equal "exits 1" "$RC" "1"
  smoke_cleaned
  check "the unreadable entry is present after Reset" test -f "$H/.config/rex/pane-themes.d/panes/unreadable"
  chmod 644 "$H/.config/rex/pane-themes.d/panes/unreadable"

  begin_case home "module_check: a failing sort of the store listing fails the smoke"
  mkdir -p "$SANDBOX/tmp/c$CASE_N" "$H/.config/rex/pane-themes.d/panes" "$H/failbin"
  printf 'rex:t1\n' > "$H/.config/rex/pane-themes.d/panes/b9"
  # A sort that fails only on the store listing (its lines start with ./).
  cat > "$H/failbin/sort" <<'SORT'
#!/bin/bash
in=$(cat)
case "$in" in ./*) echo "stub sort: failed" >&2; exit 2 ;; esac
printf '%s\n' "$in" | /usr/bin/sort "$@"
SORT
  chmod +x "$H/failbin/sort"
  smoke REX_KIT_LIVE_SMOKE=1 "PATH=$H/failbin:/usr/bin:/bin:/usr/sbin:/sbin"
  equal "exits 1" "$RC" "1"
  check_not "no session was created after sort failed" test -e "$STATE/sessions_n"

  begin_case home "module_check: a persistence failure (note) fails the smoke"
  mkdir -p "$SANDBOX/tmp/c$CASE_N" "$H/.config/rex"
  printf '%s' '{"favorites":[]}' > "$H/.config/rex/pane-themes.json"
  smoke REX_KIT_LIVE_SMOKE=1 STUB_NO_PERSIST=1
  equal "exits 1" "$RC" "1"
  smoke_cleaned

  smoke_store() {  # Healthy Set and Reset when the selected store starts out absent.
    local store="$1"; shift
    smoke REX_KIT_LIVE_SMOKE=1 "$@"
    equal "exits 0" "$RC" "0"
    smoke_cleaned
    check "Set created the selected store" test -d "$store/panes"
    check_not "Reset removed the fixture entry" test -e "$store/panes/block%3A%421"
  }
  begin_case home "module_check: an absent default store is created and left without the smoke entry"
  smoke_store "$H/.config/rex/pane-themes.d"

  begin_case home "module_check: a UTF-8 fixture block is encoded by unsigned bytes"
  smoke REX_KIT_LIVE_SMOKE=1 STUB_BLOCK_UTF8=1 LC_ALL=C USER=store
  equal "exits 0" "$RC" "0"
  smoke_cleaned "$(printf 'block:B1\303\251')"
  check_not "Reset removed the UTF-8 fixture entry" test -e "$H/.config/rex/pane-themes.d/panes/block%3A%421%C3%A9"

  begin_case home "module_check: the store path follows absolute XDG_CONFIG_HOME"
  smoke_store "$H/xdg root/rex/pane-themes.d" "XDG_CONFIG_HOME=$H/xdg root" USER=another-user
  check_not "default store was not used" test -e "$H/.config/rex/pane-themes.d"

  begin_case home "module_check: explicit .json override takes precedence over XDG"
  smoke_store "$H/custom store.d" "REX_PANE_THEME_STORE=$H/custom store.json" "XDG_CONFIG_HOME=$H/xdg"
  check_not "XDG store was not used" test -e "$H/xdg/rex/pane-themes.d"

  begin_case home "module_check: extensionless override gets .d appended"
  smoke_store "$H/custom store.d" "REX_PANE_THEME_STORE=$H/custom store"
  check_not "default store was not used" test -e "$H/.config/rex/pane-themes.d"

  begin_case home "module_check: an interrupted smoke resets the pane and removes the session"
  BG=1 smoke REX_KIT_LIVE_SMOKE=1 STUB_DO_HANG=1
  signal_at do_hang
  equal "interrupted smoke exits 130" "$RC" "130"
  check "the pane was reset to default after the interrupt" smoke_reset
  check_not "the throwaway session is gone" test -s "$STATE/sessions"
  check_not "the fixture entry is gone" test -e "$H/.config/rex/pane-themes.d/panes/block%3A%421"
fi

echo
echo "install_test: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
