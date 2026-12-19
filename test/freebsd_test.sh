#!/bin/bash
# Portable contract test, not a FreeBSD rc.subr/daemon integration test.
set -u

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

here=$(CDPATH='' cd -- "$(/usr/bin/dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
src=${here%/*}/freebsd
for asset in rex_pane_theme watch.sh init.lua; do
  [ -f "$src/$asset" ] && [ ! -L "$src/$asset" ] || fail "missing or linked service asset: $asset"
done

fixture=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/rexkit-fbsd-service-XXXXXX") || exit 1
trap '/bin/rm -rf "$fixture"' EXIT
trap 'exit 1' HUP INT TERM
/bin/mkdir "$fixture/home" "$fixture/tmp" || exit 1
cd -- "$fixture" || exit 1

isolated() {
  /usr/bin/env -i HOME="$fixture/home" TMPDIR="$fixture/tmp" PATH=/usr/bin:/bin "$@"
}

# Never run an original. Allow only a small shell grammar before redirecting
# the rc library, daemon, pidfile, launcher, Rex binary and root home. A new
# executable line requires an explicit harness update, even on FreeBSD.
render() {
  local kind=$1 line
  local daemon_args="^command_args='[a-zA-Z0-9 -]+ -P \"\\\$pidfile\" [a-zA-Z0-9 -]+ \"\\\$name\" /usr/local/libexec/rex-pane-theme-watch'$"
  local rex_args="^  /usr/local/bin/rex [a-zA-Z0-9= -]+ \"[a-zA-Z0-9/_.()' -]+\"$"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$kind:$line" in
      *:|*:'#'*) printf '%s\n' "$line" ;;
      service:'. /etc/rc.subr') printf '%s\n' '. "$FIX/rc.subr"' ;;
      service:'command=/usr/sbin/daemon') printf '%s\n' 'command="$FIX/daemon"' ;;
      service:'pidfile=/var/run/rex_pane_theme.pid') printf '%s\n' 'pidfile="$FIX/rex_pane_theme.pid"' ;;
      service:'command_args='*)
        [[ "$line" =~ $daemon_args ]] || return 1
        printf '%s%s\n' "${line%/usr/local/libexec/rex-pane-theme-watch\'}" '"$FIX/watch"'"'" ;;
      service:'name=rex_pane_theme'|service:'rcvar=rex_pane_theme_enable'|service:'load_rc_config "$name"'|\
      service:': "${rex_pane_theme_enable:=NO}"'|service:'rc_flags='|service:'rex_pane_theme_flags='|service:'run_rc_command "$1"')
        printf '%s\n' "$line" ;;
      watch:'exec /usr/bin/env -i HOME=/root PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin \'|\
      watch:'exec /usr/bin/env HOME=/root PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin \')
        printf '%sHOME="$HOME" %s\n' "${line%%HOME=/root *}" "${line#*HOME=/root }" ;;
      watch:'  /usr/local/bin/rex '*)
        [[ "$line" =~ $rex_args ]] || return 1
        printf '  "$FIX/rex" %s\n' "${line#  /usr/local/bin/rex }" ;;
      *) return 1 ;;
    esac
  done
}

isolated /bin/bash -n "$here/freebsd_test.sh" || fail 'test Bash syntax'
for asset in rex_pane_theme watch.sh; do
  [ -x "$src/$asset" ] || fail "not executable: $asset"
  isolated /bin/sh -n "$src/$asset" || fail "sh syntax: $asset"
done
render service < "$src/rex_pane_theme" > service || fail 'unsafe or unrecognized service source'
render watch < "$src/watch.sh" > watch || fail 'unsafe or unrecognized launcher source'

expected_init='do local ok, pt = pcall(require, "pane-theme") if ok then pt.setup{watcher="freebsd"} end end'
printf '%s\n' "$expected_init" > expected-init
/usr/bin/cmp -s expected-init "$src/init.lua" || fail 'guarded FreeBSD init example'

/bin/cat > rc.subr <<'SH'
load_rc_config() {
  [ "$1" = rex_pane_theme ] || exit 99
  if [ "$ENABLE" = yes ]; then rex_pane_theme_enable=YES; fi
  rex_pane_theme_flags='; printf injected > injected'
}
run_rc_command() {
  [ "$#" = 1 ] && [ "$1" = start ] && [ "$rcvar" = rex_pane_theme_enable ] || exit 99
  printf '%s\n' "$rex_pane_theme_enable" "$pidfile" > rc-seen
  [ -z "$rc_flags$rex_pane_theme_flags" ] || exit 99
  [ "$rex_pane_theme_enable" != NO ] || return 0
  [ "$rex_pane_theme_enable" = YES ] || exit 99
  # rc.subr expands command_args as a shell fragment. The harness has already
  # validated the grammar of the source and inserted only fixture destinations.
  eval '"$command" '"$command_args"
}
SH
/bin/cat > daemon <<'SH'
#!/bin/sh
printf '%s\n' "$@" > daemon-args
while [ "$#" -gt 1 ]; do shift; done
[ "$#" = 1 ] && [ "$1" = "$FIX/watch" ] || exit 99
exec /bin/sh "$1"
SH
/bin/cat > rex <<'SH'
#!/bin/sh
printf '%s\n' "$@" > rex-args
printf '%s\n' "$HOME" "$PATH" > rex-env
# These must be unset, not merely empty.
[ -z "${FIX+x}${TMPDIR+x}${REX_CONFIG+x}${XDG_CONFIG_HOME+x}${REX_PANE_THEME_STORE+x}${REX_SERVER+x}${CANARY+x}" ]
SH
/bin/chmod 700 daemon rex || exit 1

runStart() {
  isolated ENABLE="$1" FIX="$fixture" REX_CONFIG="$fixture/other.lua" XDG_CONFIG_HOME="$fixture/other" \
    REX_PANE_THEME_STORE="$fixture/elsewhere.json" REX_SERVER=fixture CANARY=fixture \
    'rc_flags=; printf injected > injected' /bin/sh service start '; printf injected > injected'
}

runStart no || fail 'service failed instead of defaulting to disabled'
printf '%s\n' NO "$fixture/rex_pane_theme.pid" > expected-rc
/usr/bin/cmp -s expected-rc rc-seen || fail 'disabled default or supervisor pidfile'
[ ! -e daemon-args ] && [ ! -e rex-args ] || fail 'disabled service invoked daemon or Rex'

runStart yes || fail 'enabled service did not launch the isolated watcher'
printf '%s\n' YES "$fixture/rex_pane_theme.pid" > expected-rc
/usr/bin/cmp -s expected-rc rc-seen || fail 'enable setting or supervisor pidfile'
printf '%s\n' -f -r -R 10 -P "$fixture/rex_pane_theme.pid" -S -T rex_pane_theme "$fixture/watch" > expected-daemon
/usr/bin/cmp -s expected-daemon daemon-args || fail 'daemon supervision, retry, logging or launcher arguments'
printf '%s\n' --autostart=false do --all -e "assert(loadfile('/root/.config/rex/pane-theme.lua'))().watch()" > expected-rex
/usr/bin/cmp -s expected-rex rex-args || fail 'Rex argv or absolute Lua module'
printf '%s\n' "$fixture/home" /sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin > expected-env
/usr/bin/cmp -s expected-env rex-env || fail 'Rex HOME or trusted PATH'
[ ! -e injected ] || fail 'arbitrary startup arguments were executed'

printf '%s\n' 'PASS: FreeBSD watcher contract (fixture only; no native service run)'
