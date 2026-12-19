#!/bin/bash
# Prism for Rex installer: installs the pane-theme module and its launchd watcher
# from this checkout. Safe to re-run.
#
# Usage:
#   ./install.sh [install] [--dry-run]
#   ./install.sh status
#   ./install.sh uninstall [--dry-run]
#   ./install.sh -h | --help
#
# How a change is made: the new init.lua (and module link) is first staged in a
# scratch folder, beside private copies of the rest of the config folder, and
# checked with `rex config check` against that exact file.
# Only then are live files replaced, each by a rename from a temp file in the same
# folder. If a later step fails, the previous files and the previous launchd job
# are put back.
#
# Test seams (environment variables, used by test/install_test.sh):
#   REX_KIT_HOME           target home folder (default: $HOME)
#   REX_BIN                the rex executable (default: found, see find_rex)
#   REX_KIT_LAUNCHCTL      the launchctl command (default: launchctl)
#   REX_KIT_UID            the user id in gui/<uid> (default: id -u)
#   REX_KIT_BOOTOUT_WAIT   seconds to wait for a booted-out job to go (default: 10)
# When REX_KIT_HOME is not the real home, REX_BIN and REX_KIT_LAUNCHCTL must be
# executables inside REX_KIT_HOME or TMPDIR (see guard_sandbox).
#
# No set -e on purpose: every step that must stop the run checks itself.
set -u

LABEL="local.rex.pane-theme-watch"
REX_URL="https://www.superlogical.com/rex/docs/installation"

# The three lines this installer adds to init.lua and owns. The middle one loads the
# module under pcall: a module that fails to load (a link to nothing, a syntax error)
# then costs only its own actions, not every action of init.lua. Only the require is
# guarded; an error in setup still fails the config, so the five-name check below
# still refuses a broken module. do ... end keeps ok and pt out of the owner's code.
BEGIN_LINE='-- rex-kit:begin pane-theme (managed by rex-kit install.sh; keep these 3 lines together)'
SETUP_LINE='do local ok, pt = pcall(require, "pane-theme") if ok then pt.setup{} end end'
# The line of the first versions: the middle of an older stanza, or a bare line.
OLD_SETUP_LINE='require("pane-theme").setup{}'
END_LINE='-- rex-kit:end pane-theme'
# Any text that refers to the module: pane-theme, but not pane-themes.json.
# Always run with LC_ALL=C: Lua names are ASCII, and [:alnum:] reads accents in UTF-8.
REF_RE='pane-theme([^[:alnum:]_-]|$)'
# The actions the module registers, by name: a count would also pass when other
# modules (rex-workspaces registers about 24) provide the actions.
ACTION_NAMES="pane_theme session_theme pane_theme_favorite pane_theme_unfavorite pane_theme_watch_restart"

# The checkout, with symlinks in the script's own path resolved.
resolve_script() {
  local src="${BASH_SOURCE[0]}" dir link
  while [ -L "$src" ]; do
    dir=$(cd "$(dirname "$src")" && pwd -P) || return 1
    link=$(readlink "$src") || return 1
    case "$link" in
      /*) src="$link" ;;
      *) src="$dir/$link" ;;
    esac
  done
  (cd "$(dirname "$src")" && pwd -P)
}
REPO=$(resolve_script) || { echo "error: cannot resolve the checkout folder" >&2; exit 1; }

HOME_DIR="${REX_KIT_HOME:-$HOME}"
LAUNCHCTL="${REX_KIT_LAUNCHCTL:-launchctl}"
UID_NUM="${REX_KIT_UID:-$(id -u)}"
DOMAIN="gui/$UID_NUM"
BOOTOUT_WAIT="${REX_KIT_BOOTOUT_WAIT:-10}"

CONF="$HOME_DIR/.config/rex"
MODULE_LINK="$CONF/pane-theme.lua"
MODULE_SRC="$REPO/lua/pane-theme.lua"
INIT="$CONF/init.lua"
AGENTS="$HOME_DIR/Library/LaunchAgents"
PLIST="$AGENTS/$LABEL.plist"
TEMPLATE="$REPO/launchd/$LABEL.plist.in"
LOGFILE="$HOME_DIR/Library/Logs/rex-pane-theme-watch.log"
STORE="$CONF/pane-themes.json"   # the store before 0.10.0; the module imports it into STORE_DIR and keeps it
STORE_DIR="$CONF/pane-themes.d"

STAMP=$(date +%Y%m%d-%H%M%S)
DRY=0
REX=""
RENDERED=""
STAGE=""
CLEAN_FILES=""
CLEAN_DIRS=""

say() { printf '%s\n' "$*"; }
step() { printf '%-8s %s\n' "$1" "$2"; }
PLAN_NOT_APPLIED='The installer did not apply the plan.'
# During apply (APPLYING=1), a failure anywhere, a helper's die included, goes
# through rollback (fail_apply) exactly once: rollback sets APPLYING=0 first.
# Drop the preflight suffix when a shared helper fails during apply.
die() {
  if [ "${APPLYING:-0}" = 1 ]; then fail_apply "${*% "$PLAN_NOT_APPLIED"}"; fi
  printf 'error: %s\n' "$*" >&2; exit 1
}

# Remember a temp file to delete at exit.
track() { CLEAN_FILES="$CLEAN_FILES$1
"; }
# Remember an (empty) temp folder to remove at exit.
track_dir() { CLEAN_DIRS="$CLEAN_DIRS$1
"; }

# Only for installer-owned scratch. Repair a directory before find tries to
# descend into it; batching chmod with '+' is too late for non-searchable parents.
make_stage_searchable() {
  find "$1" -type d ! -perm -u+rwx -exec chmod u+rwx {} \; 2>/dev/null
}

cleanup() {
  local f rc=$?
  trap '' INT TERM
  if [ -n "$CLEAN_FILES" ]; then
    printf '%s' "$CLEAN_FILES" | while IFS= read -r f; do
      [ -n "$f" ] && [ -f "$f" ] && rm -f "$f"
    done
  fi
  if [ -n "$CLEAN_DIRS" ]; then
    printf '%s' "$CLEAN_DIRS" | while IFS= read -r f; do
      case "$(basename "$f")" in .pane-theme.lua.link-*) [ -d "$f" ] && rm -rf "$f" ;; esac
    done
  fi
  [ -n "$RENDERED" ] && [ -f "$RENDERED" ] && rm -f "$RENDERED"
  # The staging folder this run made, by name. Folders copied read-only are made
  # writable first (only inside it: find does not follow links). It holds copies of
  # the owner's config, so a failure to remove it is an error.
  case "$(basename "${STAGE:-x}")" in
    rex-kit-stage-*)
      if [ -d "$STAGE" ]; then
        make_stage_searchable "$STAGE"
        rm -rf "$STAGE"
        if [ -e "$STAGE" ]; then
          printf 'error: cannot remove the staging folder %s, which holds copies of your config files; remove it by hand.\n' "$STAGE" >&2
          [ "$rc" = 0 ] && exit 1
        fi
      fi ;;
  esac
  return 0
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Prism for Rex installer

Usage:
  ./install.sh [install] [--dry-run]
  ./install.sh status
  ./install.sh uninstall [--dry-run]
  ./install.sh -h | --help

install     Link the pane-theme module into ~/.config/rex, add its three-line
            managed setup stanza to init.lua (it loads the module under pcall,
            so a module that fails to load does not take your other actions with it),
            install the launchd watcher, check and reload the Rex config. The
            config is checked in private copies of ~/.config/rex, taking fresh
            helper copies after the change. A failed step undoes this run's
            changes, or reports incomplete recovery. It leaves detected
            independent edits alone. A changed init.lua needs reload evidence
            from the same Rex server instance; Lua effects of a real reload
            cannot be undone. A failed final watcher restart is not undone
            (the run fails and explains how to recover). Safe to re-run.
status      Show what is installed and whether this checkout's module loads.
            Does not install, uninstall, or run your init.lua.
uninstall   Remove the watcher, the module link and the managed setup stanza
            in init.lua. The link (when this checkout's) and watcher stay while the config
            still needs the module: a .lua file there names it, or it asks for
            it while it loads. Needs Rex for that check. Saved themes
            (pane-themes.d) and backups are kept.

--dry-run   Print the plan without applying it. The check still runs your
            init.lua in the private copy. This is not isolation: writes by
            absolute path or through the staged module link can reach outside
            the copy.

Install and uninstall in this version use a flock on the home folder (requires
macOS lockf with its descriptor form). This does not lock out editors or older
installers. Status and --dry-run do not take the lock.

Prism does not install rex-workspaces.
EOF
}

# --- paths and the sandbox guard ---------------------------------------------

phys_dir() { (cd "$1" 2>/dev/null && pwd -P); }

# An absolute path with its folder resolved (the file itself may not exist).
canon_path() {
  local d
  d=$(phys_dir "$(dirname "$1")") || { printf '%s' "$1"; return 0; }
  printf '%s/%s' "$d" "$(basename "$1")"
}

# A file with every symlink resolved.
resolve_file() {
  local f="$1" n=0 d l
  while [ -L "$f" ]; do
    n=$((n + 1))
    [ "$n" -le 20 ] || return 1
    d=$(phys_dir "$(dirname "$f")") || return 1
    l=$(readlink "$f") || return 1
    case "$l" in
      /*) f="$l" ;;
      *) f="$d/$l" ;;
    esac
  done
  d=$(phys_dir "$(dirname "$f")") || return 1
  printf '%s/%s' "$d" "$(basename "$f")"
}

# The home folder of the account, from the account database, never from $HOME,
# which a test can set to anything.
real_home() {
  local u r
  u=$(id -un 2>/dev/null) || return 1
  case "$u" in ""|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-]*) return 1 ;; esac
  r=$(eval "cd ~$u 2>/dev/null && pwd -P") || return 1
  printf '%s' "$r"
}

within() { case "$1" in "$2"/*) return 0 ;; esac; return 1; }

HOME_PHYS=""
TMP_PHYS=""
SANDBOXED=0
compute_roots() {
  local real
  HOME_PHYS=$(phys_dir "$HOME_DIR") || HOME_PHYS="$HOME_DIR"
  TMP_PHYS=$(phys_dir "${TMPDIR:-/tmp}") || TMP_PHYS="${TMPDIR:-/tmp}"
  real=$(real_home) || real=$(phys_dir "$HOME") || real="$HOME"
  if [ "$HOME_PHYS" != "$real" ]; then SANDBOXED=1; fi
}

# True when $1 is an executable file, by absolute path, that lives under
# REX_KIT_HOME or TMPDIR once every link is resolved, and is not the real
# Rex.app. A bare name (looked up on PATH), /bin/launchctl, the real Rex binary,
# and a link in the sandbox that leads to either all fail.
standin_ok() {
  local r
  case "$1" in /*) ;; *) return 1 ;; esac
  [ -f "$1" ] && [ -x "$1" ] || return 1
  r=$(resolve_file "$1") || return 1
  # A fake Rex.app made inside the sandbox home is fine; a real one never is.
  if within "$r" "$HOME_PHYS"; then return 0; fi
  case "$r" in */Rex.app/*) return 1 ;; esac
  within "$r" "$TMP_PHYS"
}

# A sandboxed home must come with stand-ins, or the real launchd job and the
# real Rex server (same label, same socket) would be changed by a test run.
guard_sandbox() {
  [ "$SANDBOXED" = 1 ] || return 0
  [ -n "${REX_KIT_LAUNCHCTL:-}" ] || die "REX_KIT_HOME is not your home, so REX_KIT_LAUNCHCTL must name a stand-in launchctl (the real one would change your live watcher)."
  standin_ok "$LAUNCHCTL" || die "REX_KIT_LAUNCHCTL ('$LAUNCHCTL') must be an executable stand-in, by absolute path, inside REX_KIT_HOME or TMPDIR: the real launchctl would change your live watcher."
  if [ -n "${REX_BIN:-}" ]; then
    standin_ok "$REX_BIN" || die "REX_BIN ('$REX_BIN') must be an executable stand-in, by absolute path, inside REX_KIT_HOME or TMPDIR: the real rex would reload your live server."
  elif [ -n "$REX" ]; then
    standin_ok "$REX" || die "REX_KIT_HOME is not your home, so REX_BIN must name a stand-in rex: '$REX' was found, and the real rex would reload your live server."
  fi
}

# Sets CONFIG_ENV_PROBLEM and returns 1 when the environment would make the
# server read a different init.lua than the one this script edits.
CONFIG_ENV_PROBLEM=""
config_env_ok() {
  local eff name
  if [ -n "${REX_CONFIG:-}" ]; then eff="$REX_CONFIG"; name=REX_CONFIG
  elif [ -n "${XDG_CONFIG_HOME:-}" ]; then eff="$XDG_CONFIG_HOME/rex/init.lua"; name=XDG_CONFIG_HOME
  else return 0
  fi
  [ "$(canon_path "$eff")" = "$(canon_path "$INIT")" ] && return 0
  CONFIG_ENV_PROBLEM="$name makes Rex read $eff, but this script installs into $INIT. Unset $name (or point it at that file) and run again."
  return 1
}

# Prints the first executable rex, or nothing.
find_rex() {
  local cand
  if [ -n "${REX_BIN:-}" ]; then
    if [ -x "$REX_BIN" ]; then printf '%s' "$REX_BIN"; fi
    return 0
  fi
  cand=$(command -v rex 2>/dev/null)
  if [ -n "$cand" ] && [ -x "$cand" ]; then printf '%s' "$cand"; return 0; fi
  cand="$HOME_DIR/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
  if [ -x "$cand" ]; then printf '%s' "$cand"; return 0; fi
  # A sandboxed run never takes the system Rex (the guard would refuse it anyway), so
  # a test can run the installer with no Rex at all.
  [ "$SANDBOXED" = 1 ] && return 0
  cand="/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
  if [ -x "$cand" ]; then printf '%s' "$cand"; fi
  return 0
}

need_rex() {
  if [ -z "$REX" ]; then
    if [ -n "${REX_BIN:-}" ]; then
      die "REX_BIN is set to '$REX_BIN', which is not an executable file."
    fi
    if [ "$SANDBOXED" = 1 ]; then
      die "Rex was not found, and REX_KIT_HOME is not your home: set REX_BIN to a stand-in rex."
    fi
    die "Rex was not found. Install it first: $REX_URL"
  fi
}

# --- the installer lock ------------------------------------------------------------

# One installer at a time changes a home. Install and uninstall hold an flock(2) on
# the home folder itself, opened read-only on descriptor 9 of this shell and locked
# with /usr/bin/lockf (macOS; -t 0: never wait), from before they plan until they
# exit. The lock goes when the last inherited copy of the descriptor is closed;
# a descendant that keeps it open can outlive this shell. The home is never
# replaced by this script; another path to it (a link) reaches the same lock.
# Status and --dry-run do not take it. The theme store needs no installer lock.
#
# A legacy lock folder, when observed, is never taken over: an older installer
# may be running. This one-time check does not exclude mixed-version runs.
LOCKF=/usr/bin/lockf
LEGACY_LOCK="$CONF/.rex-kit-install.lock"

take_lock() {
  local rc
  [ -d "$HOME_DIR" ] || die "the home folder $HOME_DIR does not exist. $PLAN_NOT_APPLIED"
  [ -x "$LOCKF" ] || die "$LOCKF is missing, so this script cannot keep a second installer out. $PLAN_NOT_APPLIED"
  exec 9< "$HOME_DIR" || die "cannot open $HOME_DIR to lock it. $PLAN_NOT_APPLIED"
  "$LOCKF" -s -t 0 9; rc=$?
  case "$rc" in
    0) ;;
    75) die "another process holds the installer lock on $HOME_DIR. Wait for it to finish and run again. $PLAN_NOT_APPLIED" ;;
    64) die "$LOCKF rejected the required descriptor form (-s -t 0 9). This macOS may not support it. $PLAN_NOT_APPLIED" ;;
    *) die "cannot take the installer lock on $HOME_DIR ($LOCKF exit $rc). $PLAN_NOT_APPLIED" ;;
  esac
  if [ -e "$LEGACY_LOCK" ] || [ -L "$LEGACY_LOCK" ]; then
    die "$LEGACY_LOCK is the lock folder of an earlier installer version: one may be running. When no ./install.sh is running (check with: ps -ax | grep install.sh), remove that folder (rm -r \"$LEGACY_LOCK\") and run again. $PLAN_NOT_APPLIED"
  fi
}

# A backup name beside init.lua that does not exist yet. Only the installer's dry
# run calls this without the lock; it does not publish a backup. With the lock,
# no other installer can take the same name between this check and the copy.
backup_name() {
  local base cand n=0
  base="$CONF/$(basename "$1").bak-$STAMP"
  cand="$base"
  while [ -e "$cand" ] || [ -L "$cand" ]; do
    n=$((n + 1))
    cand="$base-$n"
  done
  printf '%s' "$cand"
}

# Use the existing absence convention for this service-target query (113).
# Other errors do not establish absence. launchctl(1) does not promise that code
# for print across versions; a different nonzero code is deliberately unknown.
observe_job() {
  "$LAUNCHCTL" print "$DOMAIN/$LABEL" >/dev/null 2>&1
  case $? in 0) echo loaded ;; 113) echo absent ;; *) echo unknown ;; esac
}
JOB_STATE=""
require_job_state() {
  JOB_STATE=$(observe_job)
  [ "$JOB_STATE" != unknown ] || die "cannot tell whether the watcher job is loaded; check 'launchctl print $DOMAIN/$LABEL'. $PLAN_NOT_APPLIED"
}
server_running() { "$REX" --autostart=false server status >/dev/null 2>&1; }
# Whether a Rex server runs: "running" when `rex server status` answers. A failed
# status is no proof that none runs (it may not have answered this time): "none"
# needs positive evidence, the server's socket missing (the socket the watcher's
# plist waits for); with the socket there it is "unknown" (or a stale socket left
# by a crash).
SERVER_SOCK="$HOME_DIR/Library/Application Support/rex/server.sock"
server_state() {
  if server_running; then echo running
  elif [ -e "$SERVER_SOCK" ] || [ -L "$SERVER_SOCK" ]; then echo unknown
  else echo none
  fi
}

# --- launchd job ---------------------------------------------------------------

# Poll a bounded number of times for explicit absence; a query error can be
# transient. Returns 1 if still loaded or 2 if still unknown at the last poll.
wait_gone() {
  local i=0 max=$((BOOTOUT_WAIT * 5)) state
  while :; do
    state=$(observe_job)
    [ "$state" = absent ] && return 0
    [ "$i" -ge "$max" ] && break
    i=$((i + 1))
    sleep 0.2
  done
  [ "$state" = loaded ] && return 1
  return 2
}

# A bootout can take effect despite an error. Only the observation after it can
# establish absence. For the prior job, record an attempted stop only after the
# initial query; a signal during that query must not trigger a drain wait.
STOP_ERR=""
stop_job() {
  local out rc detail=""
  case "$(observe_job)" in
    absent) return 0 ;;
    unknown) STOP_ERR="cannot tell whether the watcher job is loaded; check 'launchctl print $DOMAIN/$LABEL'"; return 1 ;;
  esac
  if [ "$1" = prior ]; then
    if ! same_bytes "$PLIST" "$PLAN_PLIST"; then
      STOP_ERR="$PLIST no longer matches the planned prior plist; not requesting bootout"
      return 1
    fi
    JOB_STOPPING=1
  fi
  out=$("$LAUNCHCTL" bootout "$DOMAIN/$LABEL" 2>&1); rc=$?
  if [ "$rc" != 0 ]; then detail="launchctl bootout failed (exit $rc): $out; "; fi
  wait_gone
  case $? in
    0) return 0 ;;
    1) STOP_ERR="${detail}the watcher job is still loaded after the launchctl bootout wait" ;;
    2) STOP_ERR="${detail}launchd did not confirm whether the watcher job is gone after bootout" ;;
  esac
  return 1
}

# launchd keeps a job loaded after its plist is deleted. Such a job is never booted
# out: if a later step failed, nothing could load it again.
require_recoverable_job() {
  if [ "$JOB_STATE" = loaded ] && ! is_file "$PLIST"; then
    die "the watcher job $LABEL is loaded, but its plist $PLIST is missing, so it could not be loaded again if a later step failed. Stop it yourself (launchctl bootout $DOMAIN/$LABEL) and run again. $PLAN_NOT_APPLIED"
  fi
}

START_ERR=""
start_job() {
  local out
  out=$("$LAUNCHCTL" bootstrap "$DOMAIN" "$PLIST" 2>&1) || { START_ERR="$out"; return 1; }
  if [ "$(observe_job)" != loaded ]; then
    START_ERR="bootstrap returned success, but launchd did not confirm the watcher was loaded; check 'launchctl print $DOMAIN/$LABEL'"
    return 1
  fi
}

# --- plist ---------------------------------------------------------------------

# Writes the template to stdout with @HOME@, @HOME_LUA@ and @REX_BIN@ replaced.
# @HOME_LUA@ sits inside a Lua string: backslash and double quote are escaped for
# Lua first. Everything is XML-escaped last.
render_plist() {
  X_REX="$REX" X_HOME="$HOME_DIR" awk '
    function rep(s, tok, val,   out, i) {
      out = ""
      while ((i = index(s, tok)) > 0) {
        out = out substr(s, 1, i - 1) val
        s = substr(s, i + length(tok))
      }
      return out s
    }
    function esc(v) { return rep(rep(rep(v, "&", "&amp;"), "<", "&lt;"), ">", "&gt;") }
    function lua(v) { return rep(rep(v, "\\", "\\\\"), "\"", "\\\"") }
    BEGIN { rex = esc(ENVIRON["X_REX"]); home = esc(ENVIRON["X_HOME"]); homelua = esc(lua(ENVIRON["X_HOME"])) }
    { print rep(rep(rep($0, "@REX_BIN@", rex), "@HOME_LUA@", homelua), "@HOME@", home) }
  ' "$TEMPLATE"
}

# Renders the plist into $RENDERED and lints it.
prepare_plist() {
  [ -f "$TEMPLATE" ] || die "the plist template is missing: $TEMPLATE"
  case "$HOME_DIR" in *[[:cntrl:]]*) die "REX_KIT_HOME contains a control character; the watcher command cannot hold it." ;; esac
  RENDERED=$(mktemp "${TMPDIR:-/tmp}/rex-kit-plist-XXXXXX") || die "cannot create a temp file"
  render_plist > "$RENDERED" || die "cannot render the plist template"
  if LC_ALL=C grep -q '@[A-Z_]*@' "$RENDERED"; then
    die "the rendered plist still has @TOKEN@ placeholders"
  fi
  plutil -lint "$RENDERED" >/dev/null 2>&1 || die "the rendered plist is not valid: $(plutil -lint "$RENDERED" 2>&1)"
}

# --- init.lua: the stanza this script owns --------------------------------------

# One pass over an init.lua. A line is rex-kit's only when Lua reads it as rex-kit's
# own top-level statement or marker comment: it starts and ends outside any string
# or comment, outside any function, block, table or parentheses, and the code
# before and after it cannot make it part of an expression. A small Lua 5.1 lexer
# (strings with escapes, long strings and comments of any level, block keywords,
# brackets, goto and ::labels:: as Rex reads them) tells. A file it cannot follow
# (an unfinished string or comment, unbalanced blocks or brackets, a character it
# does not know) owns nothing. Every line it keeps is printed byte for byte, a last
# line without a newline stays without one, and a line it writes takes the CR of the
# line it replaces, so a CRLF file stays CRLF.
# Modes:
#   state    prints "intact=N old=N stray=N legacy=N unparsed=0|1": stanzas (the
#            three lines exactly), stanzas with the older middle line, marker lines
#            that are not part of one, and bare setup lines (the line the first
#            version of this script added);
#   strip    prints the file without the stanzas of either form; bare setup lines
#            go too, but only when the file has no stanza (with one, they belong to
#            the owner);
#   convert  prints the file with its first bare setup line turned into the stanza;
#   upgrade  prints the file with every older stanza turned into the current one.
init_awk() {
  local lastnl=1
  if [ -s "$2" ] && [ -n "$(tail -c 1 "$2")" ]; then lastnl=0; fi
  LC_ALL=C awk -v sq="'" -v lastnl="$lastnl" -v mode="$1" -v begin="$BEGIN_LINE" -v setup="$SETUP_LINE" -v old="$OLD_SETUP_LINE" -v end="$END_LINE" '
    function trim(s) { sub(/[ \t\r]+$/, "", s); return s }
    function tok(c) { if (F[i] == "") F[i] = c; Z[i] = c }
    # Line n (or text in its place): the newline only where the file had one.
    function out(n, text) { if (n == NR && !lastnl) printf "%s", text; else print text }
    function cr(n) { return substr(L[n], length(L[n])) == "\r" ? "\r" : "" }
    # A line rex-kit may own: whole, at the top level, and a statement on its own.
    function own(n, text,   k) {
      if (S[n] || E[n] || D[n] || B[n] || trim(L[n]) != text) return 0
      for (k = n - 1; k >= 1 && Z[k] == ""; k--) ;
      if (k >= 1 && index(" ; ) ] } str num name end do then else repeat break true false nil ... lbl ", " " Z[k] " ") == 0) return 0
      for (k = n + 1; k <= NR && F[k] == ""; k++) ;
      if (k <= NR && index(" name local function if for while do return end else elseif until repeat break goto :: ; ", " " F[k] " ") == 0) return 0
      return 1
    }
    function marker(n, text) { return !S[n] && !D[n] && !B[n] && trim(L[n]) == text }
    function stanza(n) { return n + 2 <= NR && marker(n, begin) && own(n + 1, setup) && marker(n + 2, end) }
    function oldstanza(n) { return n + 2 <= NR && marker(n, begin) && own(n + 1, old) && marker(n + 2, end) }
    { L[NR] = $0 }
    END {
      ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_"
      DIGIT = "0123456789"
      KW = " and break do else elseif end false for function if in local nil not or repeat return then true until while "
      st = 0; q = ""; cl = ""; com = 0; depth = 0; brk = 0; bad = 0; lab = 0
      for (i = 1; i <= NR; i++) {
        S[i] = st; D[i] = depth; B[i] = brk; F[i] = ""; Z[i] = ""
        s = L[i]; n = length(s); p = 1; cont = 0
        while (p <= n && !bad) {
          if (st == 1) {                       # a short string
            c = substr(s, p, 1)
            # A backslash at the end of the line (before LF or CRLF) continues the string.
            if (c == "\\") { if (p == n || (p == n - 1 && substr(s, n, 1) == "\r")) { cont = 1; break } p += 2; continue }
            if (c == q) { st = 0; tok("str") }
            p++; continue
          }
          if (st == 2) {                       # a long string or comment
            k = index(substr(s, p), cl)
            if (k == 0) { p = n + 1; break }
            p += k - 1 + length(cl); st = 0
            if (!com) tok("str")
            continue
          }
          c = substr(s, p, 1)
          if (c == " " || c == "\t" || c == "\r" || c == "\f") { p++; continue }
          if (c == "-" && substr(s, p + 1, 1) == "-") {
            if (match(substr(s, p + 2), /^\[=*\[/)) {
              cl = "]" substr(s, p + 3, RLENGTH - 2) "]"; st = 2; com = 1; p += 2 + RLENGTH; continue
            }
            break                              # a line comment
          }
          if (c == "[" && match(substr(s, p), /^\[=*\[/)) {
            cl = "]" substr(s, p + 1, RLENGTH - 2) "]"; st = 2; com = 0; tok("str"); p += RLENGTH; continue
          }
          if (c == "\"" || c == sq) { st = 1; q = c; tok("str"); p++; continue }
          if (index(ALPHA, c)) {
            k = p
            while (p <= n && index(ALPHA DIGIT, substr(s, p, 1))) p++
            w = substr(s, k, p - k)
            if (lab == 1) { lab = 2; tok("name"); continue }   # the name of a ::label::
            if (lab) bad = 1
            if (index(KW, " " w " ")) {
              tok(w)
              if (w == "function" || w == "if" || w == "do" || w == "repeat") depth++
              else if (w == "end" || w == "until") { depth--; if (depth < 0) bad = 1 }
            } else if (w == "goto") tok("goto")                # its label name follows
            else tok("name")
            continue
          }
          if (index(DIGIT, c) || (c == "." && index(DIGIT, substr(s, p + 1, 1)))) {
            while (p <= n) {
              d = substr(s, p, 1)
              if (index(ALPHA DIGIT ".", d)) p++
              else if ((d == "+" || d == "-") && index("eE", substr(s, p - 1, 1))) p++
              else break
            }
            tok("num"); continue
          }
          if (substr(s, p, 3) == "...") { tok("..."); p += 3; continue }
          if (c == "(" || c == "[" || c == "{") { brk++; tok(c); p++; continue }
          if (c == ")" || c == "]" || c == "}") { brk--; if (brk < 0) bad = 1; tok(c); p++; continue }
          if (substr(s, p, 2) == "::") {                        # a ::label::
            if (lab == 0) { lab = 1; tok("::") } else if (lab == 2) { lab = 0; tok("lbl") } else bad = 1
            p += 2; continue
          }
          if (lab) bad = 1
          if (index("+-*/%^#=<>~;:,.", c)) {
            k = substr(s, p, 2)
            if (k == ".." || k == "==" || k == "~=" || k == "<=" || k == ">=") { tok(k); p += 2; continue }
            if (c == "~") bad = 1
            tok(c); p++; continue
          }
          bad = 1
        }
        # A short string that reaches the end of a line without a backslash is unfinished.
        if (st == 1 && !cont) bad = 1
        E[i] = st
      }
      if (st != 0 || depth != 0 || brk != 0 || lab != 0) bad = 1
      intact = 0; olds = 0; stray = 0; legacy = 0; done = 0
      if (!bad)
        for (i = 1; i <= NR; i++) { if (stanza(i)) intact++; else if (oldstanza(i)) olds++ }
      i = 1
      while (i <= NR) {
        if (!bad && (stanza(i) || oldstanza(i))) {
          if (mode == "upgrade") { print L[i]; print setup cr(i + 1); out(i + 2, L[i + 2]) }
          else if (mode != "strip" && mode != "state") { print L[i]; print L[i + 1]; out(i + 2, L[i + 2]) }
          i += 3; continue
        }
        if (!bad && !S[i] && (index(L[i], "-- rex-kit:begin pane-theme") == 1 || index(L[i], "-- rex-kit:end pane-theme") == 1)) {
          stray++
        } else if (!bad && own(i, old)) {
          legacy++
          if (mode == "strip" && intact + olds == 0) { i++; continue }
          if (mode == "convert" && !done) { print begin cr(i); print setup cr(i); out(i, end cr(i)); done = 1; i++; continue }
        }
        if (mode != "state") out(i, L[i])
        i++
      }
      if (mode == "state") printf "intact=%d old=%d stray=%d legacy=%d unparsed=%d\n", intact, olds, stray, legacy, bad
    }
  ' "$2"
}

INIT_INTACT=0
INIT_OLD=0
INIT_STRAY=0
INIT_LEGACY=0
INIT_UNPARSED=0
# Reads the file $1: the plan's copy of init.lua for install and uninstall, the live
# file for status.
read_init_state() {
  local s
  INIT_INTACT=0; INIT_OLD=0; INIT_STRAY=0; INIT_LEGACY=0; INIT_UNPARSED=0
  [ -f "$1" ] || return 0
  # awk cuts a line at a NUL byte, so a file with one is never edited.
  if ! LC_ALL=C tr -d '\000' < "$1" | cmp -s - "$1"; then INIT_UNPARSED=1; return 0; fi
  s=$(init_awk state "$1") || die "cannot read $INIT"
  INIT_INTACT=${s#intact=}; INIT_INTACT=${INIT_INTACT%% *}
  INIT_OLD=${s#*old=}; INIT_OLD=${INIT_OLD%% *}
  INIT_STRAY=${s#*stray=}; INIT_STRAY=${INIT_STRAY%% *}
  INIT_LEGACY=${s#*legacy=}; INIT_LEGACY=${INIT_LEGACY%% *}
  INIT_UNPARSED=${s#*unparsed=}
}
die_unparsed() {
  die "Prism cannot follow $INIT (an unfinished string or comment, unbalanced blocks or brackets, a NUL byte, or a character it does not know), so it cannot identify the lines it manages. This does not mean Rex rejects the file. Fix the lines Prism cannot follow, or remove the managed setup lines by hand, and run again. $PLAN_NOT_APPLIED"
}

# --- staging and checking -------------------------------------------------------

mk_stage() {
  [ -n "$STAGE" ] && return 0
  STAGE=$(mktemp -d "${TMPDIR:-/tmp}/rex-kit-stage-XXXXXX") || die "cannot create a staging folder in ${TMPDIR:-/tmp}"
}

# The most a staged config copies of the live folder's other files: 16 MiB.
STAGE_MAX=16777216

# Prints what under $1 staging must not copy: symbolic links (a copy would follow
# them out of the folder, or into the store) and anything that is neither a regular
# file nor a folder. find does not follow links. Fails when find cannot read it all.
unsafe_in() { find "$1" \( -type l -o \( ! -type f ! -type d \) \) -print 2>/dev/null; }
# Prints the bytes of the regular files under $1 (their content). Fails, printing
# nothing, when one cannot be listed or measured: an unknown size is never 0.
bytes_in() {
  local sizes
  sizes=$(find "$1" -type f -exec stat -f %z {} +) || return 1
  printf '%s\n' "$sizes" | LC_ALL=C awk 'NF == 0 { next } $0 !~ /^[0123456789]+$/ { bad = 1 } { s += $0 } END { if (bad) exit 1; printf "%d", s }'
}
die_unsafe() {
  die "cannot stage $CONF for the check: $1 is a symbolic link or a special file, which a copy would follow out of the folder (or into the saved themes). Move it out of $CONF, or replace it with a regular file or folder, and run again. $PLAN_NOT_APPLIED"
}
die_big() {
  die "cannot stage $CONF for the check: its files (without init.lua, the module link, the saved themes and the backups) hold more than $STAGE_MAX bytes. Move what the config does not need out of $CONF and run again. $PLAN_NOT_APPLIED"
}

# Private copies of every other entry of the live config folder, dotfiles included,
# in $STAGE/support, made once per run: so Lua that writes next to its own config
# during a check writes into the copies, never into the live folder. Left out:
# init.lua and the module link (staged by stage_conf), the store, backups, temp
# files and the installer lock. A link, a special file or more than STAGE_MAX bytes
# of file content is refused, never followed or cut short; so is a size that cannot
# be read. The size is measured before each entry is copied and the whole copy is
# measured again after, so a file that grows during the copy is refused then; the
# copy may briefly hold more until it is removed. Lua that writes by absolute path
# (through $HOME, say) is not isolated by this.
SUPPORT=""   # the copies stage_conf uses: $STAGE/support, or $STAGE/post after the change
stage_support() {
  mk_stage
  SUPPORT="$STAGE/support"
  [ -d "$SUPPORT" ] || snapshot_support "$SUPPORT"
}
# The check after the change takes fresh copies (another program may have saved a
# helper since the plan), with the same refusals and limits, into $STAGE/post.
fresh_support() {
  mk_stage
  remove_staged "$STAGE/post"
  SUPPORT="$STAGE/post"
  snapshot_support "$SUPPORT"
}
# Removes a folder inside the stage, making its folders writable and searchable
# first (only inside the stage: find does not follow links). Dies when it cannot.
remove_staged() {
  case "$1" in "$STAGE"/*) ;; *) die "refusing to remove $1: not inside the staging folder" ;; esac
  [ -d "$1" ] && make_stage_searchable "$1"
  rm -rf "$1"
  absent "$1" || die "cannot remove the previous staged copy $1. $PLAN_NOT_APPLIED"
}
# Copies of the config folder's other entries into the new folder $1.
snapshot_support() {
  local e b bad n total=0
  mkdir "$1" || die "cannot create $1. $PLAN_NOT_APPLIED"
  [ -d "$CONF" ] || return 0
  for e in "$CONF"/* "$CONF"/.[!.]* "$CONF"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    b=$(basename "$e")
    case "$b" in init.lua|pane-theme.lua|pane-themes.json*|pane-themes.d|pane-themes.d.*|*.bak-*|*.tmp-*|.rex-kit-install.lock*|.pane-theme.lua.link-*) continue ;; esac
    bad=$(unsafe_in "$e") || die "cannot read all of $e to stage it. $PLAN_NOT_APPLIED"
    [ -z "$bad" ] || die_unsafe "$(printf '%s\n' "$bad" | head -n 1)"
    n=$(bytes_in "$e") || die "cannot measure $e to stage it. $PLAN_NOT_APPLIED"
    total=$((total + n))
    [ "$total" -le "$STAGE_MAX" ] || die_big
    cp -Rp "$e" "$1/$b" || die "cannot copy $e to stage it. $PLAN_NOT_APPLIED"
  done
  # What was copied, once more: a file may have changed since it was looked at.
  bad=$(unsafe_in "$1") || die "cannot read the staged copy. $PLAN_NOT_APPLIED"
  [ -z "$bad" ] || die_unsafe "$(printf '%s\n' "$bad" | head -n 1)"
  n=$(bytes_in "$1") || die "cannot measure the staged copy. $PLAN_NOT_APPLIED"
  [ "$n" -le "$STAGE_MAX" ] || die_big
  # Read-only folders are copied read-only; the copy must be removable.
  find "$1" -type d -exec chmod u+rwx {} + || die "cannot prepare the staged copy. $PLAN_NOT_APPLIED"
}

# A copy of the config folder as it would be: $1 is the init.lua text, $2 the
# target of the module link (empty: no link), and a new copy of the support copies
# ($SUPPORT; stage_support makes them at the first call), so a check never sees what
# an earlier one wrote. A copy that cannot be removed is never reused. Sets STAGED_INIT.
STAGED_INIT=""
stage_conf() {
  [ -n "$SUPPORT" ] || stage_support
  remove_staged "$STAGE/conf"
  cp -Rp "$SUPPORT" "$STAGE/conf" || die "cannot create $STAGE/conf"
  cp "$1" "$STAGE/conf/init.lua" || die "cannot stage init.lua"
  if [ -n "$2" ]; then ln -s "$2" "$STAGE/conf/pane-theme.lua" || die "cannot stage the module link"; fi
  STAGED_INIT="$STAGE/conf/init.lua"
}

# Runs `rex config check --json` against exactly the file $1 and reads the names
# of the actions it registers (the "actions" list; resume rules have names too).
CHECK_OUT=""
CHECK_RC=0
CHECK_FILE=""
CHECK_NAMES=""
CHECK_MISSING=""
run_check() {
  local n
  CHECK_FILE="$1"
  CHECK_OUT=$(env REX_CONFIG="$1" "$REX" --autostart=false config check --json 2>&1); CHECK_RC=$?
  CHECK_NAMES=$(printf '%s\n' "$CHECK_OUT" | awk '
    /^  "actions": \[$/ { on = 1; next }
    on && /^  \]/ { on = 0 }
    on && /^      "name": "/ { s = $0; sub(/^      "name": "/, "", s); sub(/",?$/, "", s); print s }' | tr '\n' ' ')
  CHECK_MISSING=""
  for n in $ACTION_NAMES; do
    case " $CHECK_NAMES " in *" $n "*) ;; *) CHECK_MISSING="$CHECK_MISSING $n" ;; esac
  done
}
check_registers_actions() { [ "$CHECK_RC" = 0 ] && [ -z "$CHECK_MISSING" ]; }
check_has() { case " $CHECK_NAMES " in *" $1 "*) return 0 ;; esac; return 1; }

# Put before the staged init.lua of uninstall's dependency check (the module link
# left out). It wraps require, dofile and loadfile: a request for pane-theme (the
# name, or a path ending in /pane-theme.lua, in any case: macOS disks usually fold
# case) registers the action rex_kit_wants_pane_theme and fails, so a config that
# reaches the module by an absolute path, by a name it builds, or under pcall is
# still seen to need it. It registers rex_kit_probe_ready first: without that action
# the probe did not run and the check proves nothing. Only what runs while the config
# loads is seen: a require inside an action, a timer or a handler is not (the textual
# check in cmd_uninstall covers the ones that name pane-theme), nor a custom loader
# or text loaded with loadstring. The Lua must have no comments: stage_probe joins it
# into the first line of the staged init.lua, so its line numbers stay.
PROBE_LUA='do
  local real_require, real_dofile, real_loadfile, asked = require, dofile, loadfile, false
  local function wanted()
    if not asked then
      asked = true
      rex.action{ name = "rex_kit_wants_pane_theme", title = "rex-kit probe", run = function() end }
    end
    error("rex-kit: pane-theme is not installed", 2)
  end
  local function module_path(f)
    if type(f) ~= "string" then return false end
    f = f:lower()
    return f == "pane-theme.lua" or f:match("/pane%-theme%.lua$") ~= nil
  end
  rex.action{ name = "rex_kit_probe_ready", title = "rex-kit probe", run = function() end }
  require = function(n, ...)
    if type(n) == "string" and n:lower() == "pane-theme" then wanted() end
    return real_require(n, ...)
  end
  dofile = function(f, ...)
    if module_path(f) then wanted() end
    return real_dofile(f, ...)
  end
  loadfile = function(f, ...)
    if module_path(f) then wanted() end
    return real_loadfile(f, ...)
  end
end'
stage_probe() {
  { printf '%s ' "$PROBE_LUA" | tr '\n' ' '; cat "$STAGED_INIT"; } > "$STAGED_INIT.probe" && mv -f "$STAGED_INIT.probe" "$STAGED_INIT" || die "cannot stage the probe"
}
# On a failed check, what Rex said about the file: the messages of its JSON report
# (or, when there are none, its lines that are not indented). The config is not run
# a second time to say why.
show_check() {
  local msgs
  [ "$CHECK_RC" != 0 ] || return 0
  msgs=$(printf '%s\n' "$CHECK_OUT" | LC_ALL=C sed -n 's/^ *"message": "\(.*\)",\{0,1\}$/\1/p')
  if [ -n "$msgs" ]; then printf '%s\n' "$msgs" >&2; else printf '%s\n' "$CHECK_OUT" | grep -v -E '^[[:space:]]' >&2; fi
}

# The config as this run left it, checked in a private copy: fresh copies of the
# other files, a copy of the installed init.lua, and the intended module link.
# Check the copied init against CAND and, when managing the link, validate the live
# path after staging. The private install check points directly at the checkout;
# it must not follow an edited live link. Sets CHECK_* and POST_ERR.
# init.lua must hold CAND: the bytes this run wrote, or, when it did not change it,
# the plan's copy. What is at its path must be the regular file this run wrote, or
# what the plan saw (INIT_SEEN): a link this run left alone is fine, a retargeted or
# replaced one is not. A dangling link or a missing file is staged as CAND (empty).
POST_ERR=""
check_installed() {
  local src="$CAND" target="" want="$INIT_SEEN" err
  POST_ERR=""
  err="$INIT changed during the run (another program changed it); this run did not write it"
  case "$UNDO_INIT" in
    file:*|remove) want=file; err="$INIT is not the file this run wrote (another program changed or removed it meanwhile)" ;;
  esac
  if [ -f "$INIT" ]; then src="$INIT"; fi
  case "$1" in
    src) target="$MODULE_SRC" ;;
    keep) target=$(existing_link_target) ;;
  esac
  fresh_support
  stage_conf "$src" "$target"
  if { [ "$1" = src ] && ! link_is_ours; } || { [ "$1" = none ] && ! absent "$MODULE_LINK"; }; then
    MODULE_CONFLICT=1
    POST_ERR="$MODULE_LINK no longer matches the planned module link state"
    return 1
  fi
  # The private copy itself, not the live path (which another program may save to
  # at any time), must be the file this run meant to leave; what is at the path is
  # looked at after the copy, so a link retargeted before it is seen.
  { [ "$(init_seen)" = "$want" ] && same_bytes "$STAGED_INIT" "$CAND"; } || { POST_ERR="$err"; return 1; }
  run_check "$STAGED_INIT"
}

# --- install: plans (not applied here) -----------------------------------------

LINK_PLAN=""
LINK_PLANNED=""   # where the module link pointed when planned
plan_link() {
  local cur
  [ -f "$MODULE_SRC" ] || die "the module is missing from the checkout: $MODULE_SRC"
  if [ -L "$MODULE_LINK" ]; then
    [ -d "$MODULE_LINK" ] && die "$MODULE_LINK points at a folder; move it away and run again"
    cur=$(readlink "$MODULE_LINK")
    LINK_PLANNED="$cur"
    if [ "$cur" = "$MODULE_SRC" ]; then LINK_PLAN=skip; else LINK_PLAN=replace; fi
  elif [ -d "$MODULE_LINK" ]; then
    die "$MODULE_LINK is a folder; move it away and run again"
  elif [ -e "$MODULE_LINK" ]; then
    LINK_PLAN=backup
  else
    LINK_PLAN=create
  fi
}

CAND=""
INIT_PLAN=""
# The candidate init.lua: the planned one plus the stanza at the end (or the stanza alone).
stage_append() {
  if [ -f "$PLAN_INIT" ]; then
    INIT_PLAN=append
    { cat "$PLAN_INIT"
      if [ -s "$PLAN_INIT" ] && [ -n "$(tail -c 1 "$PLAN_INIT")" ]; then printf '\n'; fi
      printf '%s\n%s\n%s\n' "$BEGIN_LINE" "$SETUP_LINE" "$END_LINE"
    } > "$CAND" || die "cannot stage init.lua"
  else
    INIT_PLAN=create
    printf '%s\n%s\n%s\n' "$BEGIN_LINE" "$SETUP_LINE" "$END_LINE" > "$CAND" || die "cannot stage init.lua"
  fi
}
# Decides what init.lua becomes, stages it, and refuses to apply the plan when
# the staged config does not load or does not register the actions. Every decision
# and the candidate come from the plan's copy (PLAN_INIT), never a later live read.
plan_init() {
  mk_stage
  CAND="$STAGE/init.cand"
  snapshot_plan
  INIT_PLAN=""
  [ -d "$INIT" ] && die "$INIT is a folder"
  read_init_state "$PLAN_INIT"
  [ "$INIT_UNPARSED" = 0 ] || die_unparsed
  if [ "$INIT_STRAY" != 0 ]; then
    die "init.lua has a Prism-managed setup stanza that was edited or is incomplete ($INIT). Fix it by hand (restore the three lines exactly, or delete them) and run again. $PLAN_NOT_APPLIED"
  fi
  if [ "$INIT_OLD" != 0 ]; then
    INIT_PLAN=upgrade
    init_awk upgrade "$PLAN_INIT" > "$CAND" || die "cannot stage init.lua"
  elif [ "$INIT_INTACT" != 0 ]; then
    INIT_PLAN=unchanged
    cp "$PLAN_INIT" "$CAND" || die "cannot stage init.lua"
  elif [ "$INIT_LEGACY" != 0 ]; then
    INIT_PLAN=convert
    init_awk convert "$PLAN_INIT" > "$CAND" || die "cannot stage init.lua"
  else
    # Some other file may already load the module through its own lines.
    if [ -f "$PLAN_INIT" ] && LC_ALL=C grep -q -E -e "$REF_RE" "$PLAN_INIT"; then
      stage_conf "$PLAN_INIT" "$MODULE_SRC"
      run_check "$STAGED_INIT"
      if check_registers_actions; then
        INIT_PLAN=foreign
        cp "$PLAN_INIT" "$CAND" || die "cannot stage init.lua"
      fi
    fi
    if [ -z "$INIT_PLAN" ]; then stage_append; fi
  fi
  if [ "$INIT_PLAN" != foreign ]; then
    stage_conf "$CAND" "$MODULE_SRC"
    run_check "$STAGED_INIT"
    # The lexer converts only a bare setup line that is a top-level statement of its
    # own; should the converted file still not register the actions (the line sits
    # in code that never runs, say), append the stanza instead.
    if [ "$INIT_PLAN" = convert ] && ! check_registers_actions; then
      stage_append
      stage_conf "$CAND" "$MODULE_SRC"
      run_check "$STAGED_INIT"
    fi
  fi
  if ! check_registers_actions; then
    show_check
    if [ "$CHECK_RC" = 0 ]; then
      echo "error: the staged init.lua loads but does not register the pane-theme actions (missing:$CHECK_MISSING). $PLAN_NOT_APPLIED" >&2
      # The managed line loads the module under pcall, so the reason is silent there:
      # check this checkout's module alone (never init.lua) and say why.
      if check_module_alone && ! check_registers_actions; then
        echo "error: this checkout's module $MODULE_SRC does not load: $(module_failure)" >&2
      fi
    else
      echo "error: 'rex config check' failed on the staged init.lua. $PLAN_NOT_APPLIED" >&2
    fi
    exit 1
  fi
  case "$INIT_PLAN" in
    convert|append|create|upgrade)
      case "$INIT_SEEN" in link:*)
        die "$INIT is a symbolic link (to ${INIT_SEEN#link:}). This script replaces files by rename and would break the link. Add these three lines to the file it points to, or replace the link with a regular file, and run again. $PLAN_NOT_APPLIED" ;;
      esac ;;
  esac
}

# What is at init.lua, without reading it: "file" (a regular file), "link:<its text>",
# "other" (a folder, a special file) or "absent".
init_seen() {
  local t
  if [ -L "$INIT" ]; then t=$(readlink "$INIT") || return 1; printf 'link:%s' "$t"
  elif [ -f "$INIT" ]; then printf file
  elif [ -e "$INIT" ]; then printf other
  else printf absent
  fi
}

# Copies of init.lua, the plist and the module file as they are when the run plans
# its change: what each must still hold when the run comes to change it. init.lua is
# copied through a link too: every plan decision is made from that one copy. What is
# at its path (INIT_SEEN) is recorded apart, before and after the copy, so the two are
# one observation; a run that leaves init.lua alone needs it to be that at the end.
# Nothing there, a dangling link or a file it cannot read is never a reason to write
# over what appears later: a plan from nothing expects nothing at publication.
INIT_SEEN=""
snapshot_plan() {
  PLAN_INIT="$STAGE/init.plan"; PLAN_PLIST="$STAGE/plist.plan"; PLAN_MODULE="$STAGE/module.plan"
  rm -f "$PLAN_INIT" "$PLAN_PLIST" "$PLAN_MODULE"
  INIT_SEEN=$(init_seen) || die "cannot read the link $INIT. $PLAN_NOT_APPLIED"
  if [ -f "$INIT" ]; then cp -p "$INIT" "$PLAN_INIT" || die "cannot read $INIT. $PLAN_NOT_APPLIED"; fi
  [ "$(init_seen)" = "$INIT_SEEN" ] || die "$INIT changed while this run read it. Run again. $PLAN_NOT_APPLIED"
  if is_file "$PLIST"; then cp -p "$PLIST" "$PLAN_PLIST" || die "cannot read $PLIST. $PLAN_NOT_APPLIED"; fi
  if is_file "$MODULE_LINK"; then cp -p "$MODULE_LINK" "$PLAN_MODULE" || die "cannot read $MODULE_LINK. $PLAN_NOT_APPLIED"; fi
}

PLIST_PLAN=""
plan_plist() {
  prepare_plist
  if [ -L "$PLIST" ]; then
    die "$PLIST is a symbolic link (to $(readlink "$PLIST")); this script will not write through it. Replace it with a regular file (rm \"$PLIST\"), or manage the watcher yourself, and run again. $PLAN_NOT_APPLIED"
  fi
  [ -d "$PLIST" ] && die "$PLIST is a folder; move it away and run again. $PLAN_NOT_APPLIED"
  require_job_state
  require_recoverable_job
  if same_bytes "$PLAN_PLIST" "$RENDERED"; then PLIST_PLAN=current; else PLIST_PLAN=changed; fi
}

# --- install: undo records and rollback -----------------------------------------

# Each record is written before its step, so a signal at any point finds it; the
# rollback then looks at what is really there and undoes only what happened.
# copy:<backup> means the backup was being made and the file itself not yet
# replaced; file:<backup> means the backup is complete.
UNDO_LINK=""      # remove | link:<old target> | unlinked:<old target> (uninstall removed it) | copy:<backup> | file:<backup>
UNDO_INIT=""      # remove | copy:<backup> | file:<backup>
UNDO_PLIST=""     # remove | copy:<backup> | file:<backup> | moved:<backup> (the plist was moved aside)
UNDO_CONFDIR=""   # the topmost folder this run created for $CONF
JOB_STOPPING=0    # set immediately before requesting bootout of the prior job
JOB_STARTED=0     # set before this run starts a job
RELOAD_TRIED=0
ROLLBACK_BAD=0
CONFLICT=0        # 1 when the rollback left another program's change in place
MODULE_CONFLICT=0 # a watcher would load a module other than the one we expected
PLAN_INIT=""      # copies of init.lua, the plist and a module file as they were when planned
PLAN_PLIST=""
PLAN_MODULE=""
APPLYING=0        # 1 from the first live change until the last step is done

# --- ownership of what this run writes ----------------------------------------------
#
# The installer lock keeps other installers out, not an editor or a sync tool. So
# this run never overwrites, restores or removes a file unless it still holds
# exactly the bytes this run expects there: the bytes it planned from (before it
# writes) or the bytes it wrote (before it undoes). A file that holds anything else
# was saved by another program: it is left as it is, the backup of the version from
# before this run is kept, and the run fails (or the rollback says it is
# incomplete). These checks are not atomic with the action that follows. An edit
# can still land between the last check and the rename, unlink or bootstrap.

# A regular file, not a link.
is_file() { [ -f "$1" ] && [ ! -L "$1" ]; }
# $1 is a regular file whose bytes are those of the file $2.
same_bytes() { is_file "$1" && is_file "$2" && cmp -s "$1" "$2"; }
# Nothing at all at $1.
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
# $1 holds what $2 says: "-" for nothing there, "@link" for the module link this
# checkout makes (at $MODULE_LINK), else the bytes of the file $2.
holds() {
  case "$2" in
    -) absent "$1" ;;
    @link) [ "$1" = "$MODULE_LINK" ] && link_is_ours ;;
    *) same_bytes "$1" "$2" ;;
  esac
}
# The module link this checkout makes.
link_is_ours() { [ -L "$MODULE_LINK" ] && [ "$(readlink "$MODULE_LINK")" = "$MODULE_SRC" ]; }

# Replaces $2 with a copy of $1, by rename from a temp file in $2's folder; $1's
# mode is kept. With $3, only when $2 still holds $3 (see holds) just before the
# rename; returns 2 when it does not.
restore_atomic() {
  local tmp
  tmp=$(mktemp "$(dirname "$2")/.$(basename "$2").tmp-XXXXXX") || return 1
  track "$tmp"
  cp -p "$1" "$tmp" || { rm -f "$tmp"; return 1; }
  if [ -n "${3:-}" ] && ! holds "$2" "$3"; then rm -f "$tmp"; return 2; fi
  mv -f "$tmp" "$2" || { rm -f "$tmp"; return 1; }
}

# Publishes init.lua from $1 by rename in its own folder, preserving its mode.
# Only record a publication attempt once $2 still holds $3 (see holds). If
# another writer already put the candidate there, don't undo it as ours.
write_atomic() {
  local tmp
  tmp=$(mktemp "$(dirname "$2")/.$(basename "$2").tmp-XXXXXX") || return 1
  track "$tmp"
  if [ -f "$2" ]; then
    cp -p "$2" "$tmp" || { rm -f "$tmp"; return 1; }
  else
    chmod 644 "$tmp" || { rm -f "$tmp"; return 1; }
  fi
  cat "$1" > "$tmp" || { rm -f "$tmp"; return 1; }
  if ! holds "$2" "$3"; then
    UNDO_INIT=""  # no write attempted; leave the prior backup for recovery
    rm -f "$tmp"
    return 2
  fi
  if [ "$3" = - ]; then UNDO_INIT=remove; else UNDO_INIT="file:$3"; fi
  mv -f "$tmp" "$2" || { rm -f "$tmp"; return 1; }
}

# Makes $2 a symlink to $1 by rename. The link is built inside a folder that
# mktemp names (never a name anybody can predict) beside $2.
swap_link() {
  local d
  d=$(mktemp -d "$(dirname "$2")/.pane-theme.lua.link-XXXXXX") || return 1
  track_dir "$d"
  if ln -s "$1" "$d/link" && mv -f "$d/link" "$2"; then rmdir "$d"; return 0; fi
  rm -f "$d/link"; rmdir "$d"
  return 1
}

undo_bad() { ROLLBACK_BAD=1; step undo "COULD NOT RESTORE: $1"; }
# Another program changed what this run wrote: leave it, keep the backup.
undo_kept() {
  CONFLICT=1
  if [ "$1" = "$MODULE_LINK" ]; then MODULE_CONFLICT=1; fi
  undo_bad "$1 was changed by another program while this run was changing it, so it was left as it is now${2:+; the version from before this run is $2}"
}

# Undoes one file record. $1 the record, $2 the file, $3 the bytes this run wrote
# there, $4 its name in messages.
#   copy:<bak>   the backup was being made; the file was not replaced: drop the backup.
#   file:<bak>   the file was (or was about to be) replaced: when it still holds the
#                backup's bytes, nothing to do; when it holds what this run wrote,
#                put the backup back; anything else is another program's.
#   moved:<bak>  uninstall moved the plist aside: move it back, unless something
#                new is there now.
#   remove       this run created the file: remove it while it holds what it wrote.
undo_file() {
  local bak
  case "$1" in
    copy:*) rm -f "${1#copy:}" ;;
    file:*)
      bak=${1#file:}
      if same_bytes "$2" "$bak"; then
        rm -f "$bak"
      elif same_bytes "$2" "$3"; then
        restore_atomic "$bak" "$2" "$3"
        case $? in
          0) rm -f "$bak"; step undo "$4 restored" ;;
          2) undo_kept "$4" "$bak" ;;
          *) undo_bad "$4 (the version from before this run is $bak)" ;;
        esac
      else
        undo_kept "$4" "$bak"
      fi ;;
    moved:*)
      bak=${1#moved:}
      if absent "$bak"; then
        same_bytes "$2" "$PLAN_PLIST" || undo_bad "$4: the planned bytes are not at $2 or at $bak"
      elif ! same_bytes "$bak" "$PLAN_PLIST"; then
        undo_kept "$bak"
      elif absent "$2"; then
        if mv -n "$bak" "$2" && absent "$bak"; then step undo "$4 moved back"; else undo_bad "$4 (it is at $bak)"; fi
      else
        undo_kept "$4" "$bak"
      fi ;;
    remove)
      if same_bytes "$2" "$3"; then
        if rm -f "$2" && absent "$2"; then step undo "$4 removed (there was none)"; else undo_bad "removing the new $4"; fi
      elif ! absent "$2"; then
        undo_kept "$4"
      fi ;;
  esac
}

# Puts back what this run changed. Order: stop a job this run started, put the
# files back (plist, init.lua, module link), and only then start the previous
# job, so it never runs on files of the rejected change; then reload the server.
# INT and TERM are ignored from here on, whoever started the rollback: a signal
# must not leave it half done. Every caller exits right after it.
rollback() {
  local bak old d job_clear=1 job_now
  trap '' INT TERM
  APPLYING=0
  step undo "putting the previous state back"
  if [ "$JOB_STARTED" = 1 ]; then
    if ! stop_job new; then
      job_clear=0
      undo_bad "stopping the watcher job this run tried to start: $STOP_ERR"
    fi
  elif [ "$JOB_STOPPING" = 1 ] && ! wait_gone; then
    # Another bootout would not tell us whether the first one took effect. What is
    # seen at the end (still loaded, or launchd not answering) is reported there.
    job_clear=0
  fi
  # Each file is put back only while it holds exactly what this run wrote there
  # (undo_file); one that holds anything else is another program's and stays.
  undo_file "$UNDO_PLIST" "$PLIST" "$RENDERED" "the watcher plist"
  undo_file "$UNDO_INIT" "$INIT" "$CAND" "$INIT"
  case "$UNDO_LINK" in
    link:*)
      old=${UNDO_LINK#link:}
      if [ -L "$MODULE_LINK" ] && [ "$(readlink "$MODULE_LINK")" = "$old" ]; then
        :  # never changed, or already back
      elif link_is_ours; then
        if swap_link "$old" "$MODULE_LINK"; then step undo "module link restored (-> $old)"; else undo_bad "the module link (it pointed at $old)"; fi
      else
        undo_kept "$MODULE_LINK"
      fi ;;
    unlinked:*)
      old=${UNDO_LINK#unlinked:}
      if [ -L "$MODULE_LINK" ] && [ "$(readlink "$MODULE_LINK")" = "$old" ]; then
        :  # never removed
      elif absent "$MODULE_LINK"; then
        if swap_link "$old" "$MODULE_LINK"; then step undo "module link restored (-> $old)"; else undo_bad "the module link (it pointed at $old)"; fi
      else
        undo_kept "$MODULE_LINK"
      fi ;;
    copy:*) rm -f "${UNDO_LINK#copy:}" ;;
    file:*)
      bak=${UNDO_LINK#file:}
      if same_bytes "$MODULE_LINK" "$bak"; then
        rm -f "$bak"  # the file was never replaced by the link
      elif link_is_ours; then
        # Looked at again right before the rename: a file saved there during the copy stays.
        restore_atomic "$bak" "$MODULE_LINK" @link
        case $? in
          0) rm -f "$bak"; step undo "module file restored" ;;
          2) undo_kept "$MODULE_LINK" "$bak" ;;
          *) undo_bad "the module file (the old copy is $bak)" ;;
        esac
      else
        undo_kept "$MODULE_LINK" "$bak"
      fi ;;
    remove)
      if link_is_ours; then
        if rm -f "$MODULE_LINK" && [ ! -L "$MODULE_LINK" ]; then step undo "module link removed (there was none)"; else undo_bad "removing the new module link $MODULE_LINK"; fi
      elif ! absent "$MODULE_LINK"; then
        undo_kept "$MODULE_LINK"
      fi ;;
  esac
  if [ -n "$UNDO_CONFDIR" ]; then
    d="$CONF"
    while rmdir "$d" 2>/dev/null && [ "$d" != "$UNDO_CONFDIR" ]; do d=$(dirname "$d"); done
  fi
  if [ "$JOB_STOPPING" = 1 ]; then
    job_now=$(observe_job)
    if [ "$job_now" = loaded ]; then
      undo_bad "a watcher job is still loaded (the bootout did not take effect within the wait, or it is still stopping), so the prior watcher was not started again; while it is loaded there is nothing to start. If 'launchctl print $DOMAIN/$LABEL' later shows it absent, verify $PLIST and run: launchctl bootstrap $DOMAIN $PLIST"
    elif [ "$job_now" != absent ]; then
      undo_bad "launchd did not say whether the watcher job is gone, so the prior watcher was not started again. When 'launchctl print $DOMAIN/$LABEL' confirms absence, verify $PLIST and run: launchctl bootstrap $DOMAIN $PLIST"
    elif [ "$job_clear" = 0 ]; then
      undo_bad "the watcher job was not confirmed gone within the wait (launchd lists it as absent now), so the prior watcher was not started again. Verify $PLIST and run: launchctl bootstrap $DOMAIN $PLIST"
    elif ! same_bytes "$PLIST" "$PLAN_PLIST"; then
      undo_bad "the prior watcher was not restarted: $PLIST is missing or changed. Restore the prior plist before running: launchctl bootstrap $DOMAIN $PLIST"
    elif [ "$MODULE_CONFLICT" = 1 ]; then
      undo_bad "the prior watcher was not restarted on a different module. Check $MODULE_LINK before running: launchctl bootstrap $DOMAIN $PLIST"
    elif start_job; then
      step undo "the previous watcher job is loaded again"
    else
      undo_bad "reloading the prior watcher job: $START_ERR. Check 'launchctl print $DOMAIN/$LABEL'; if absent, run: launchctl bootstrap $DOMAIN $PLIST"
    fi
  fi
  if [ "$CONFLICT" = 1 ] && [ "$RELOAD_TRIED" = 1 ]; then
    undo_bad "the running Rex server was not reloaded: the config holds another program's change; reload it yourself once it is right (rex config reload)"
  elif [ "$RELOAD_TRIED" = 1 ] && [ -n "$REX" ] && [ "$(server_state)" != none ]; then
    if "$REX" --autostart=false config reload >/dev/null 2>&1; then
      step undo "the server accepted a reload request for the restored config; the load is unverified"
    else
      undo_bad "reloading the restored config in the running Rex server (run 'rex config reload')"
    fi
  fi
  if [ "$ROLLBACK_BAD" = 0 ]; then
    say "Prism restored the previous files and watcher job."
  else
    say "Prism rollback was incomplete; see the lines above. Backups are in $CONF (*.bak-$STAMP)."
  fi
}

# A failure after the first live change: say why, put everything back, exit 1.
fail_apply() {
  printf 'error: %s\n' "$*" >&2
  rollback
  exit 1
}

# INT and TERM during the apply steps roll back; a second signal is ignored while
# that happens, as during any rollback. (A Ctrl-C reaches this script in a
# terminal; a shell that starts it in the background has SIGINT ignored for it,
# which no trap can undo.)
on_signal() {
  trap '' INT TERM
  printf '\ninterrupted\n' >&2
  if [ "$APPLYING" = 1 ]; then rollback; fi
  exit 130
}
trap on_signal INT TERM

# Rex does not name the file it reads. A changed init.lua needs a new generation
# and hash from the same server instance. Take all three from one typed JSON reply.
json_get() {  # json_get <json> <key path> <type>: prints the raw value when it has that type
  [ "$(printf '%s' "$1" | plutil -type "$2" -o - - 2>/dev/null)" = "$3" ] || return 1
  printf '%s' "$1" | plutil -extract "$2" raw -n -o - - 2>/dev/null
}
server_config() {  # prints "generation hash", or with $1=1 "instance-token generation hash"
  local out gen hash instance
  out=$("$REX" --autostart=false api call server.status 2>/dev/null) || return 0
  gen=$(json_get "$out" config.generation integer) || return 0
  # Digits only, and few enough for the shell to compare (18 digits fit in 63 bits).
  case "$gen" in ""|*[!0123456789]*) return 0 ;; esac
  [ "${#gen}" -le 18 ] || return 0
  hash=$(json_get "$out" config.hash string) || return 0
  if [ "${1:-0}" = 1 ]; then
    # Encode the raw opaque id, so shell substitution cannot drop trailing newlines.
    instance=$(set -o pipefail; json_get "$out" instance_id string | /usr/bin/base64) || return 0
    [ -n "$instance" ] || return 0
    printf '%s ' "$instance"
  fi
  printf '%s %s' "$gen" "$hash"
}
RELOAD_ERR=""
reload_and_verify() {
  local pre post
  pre=$(server_config "$1")
  RELOAD_TRIED=1
  if ! "$REX" --autostart=false config reload >/dev/null 2>&1; then
    RELOAD_ERR="'rex config reload' failed"
    return 1
  fi
  post=$(server_config "$1")
  if [ -z "$pre" ] || [ -z "$post" ]; then
    if [ "$1" = 1 ]; then
      RELOAD_ERR="server.status did not provide a usable instance id, generation and hash before and after reload; cannot confirm the config changed"
      return 1
    fi
    step ok "config reloaded in the running Rex server (Rex's config generation and path are unverified; the installer did not rewrite init.lua)"
    RELOAD_STATE="the running Rex server was reloaded, unverified"
    return 0
  fi
  if [ "$1" = 1 ]; then
    if [ "${pre%% *}" != "${post%% *}" ]; then
      RELOAD_ERR="the Rex server instance changed during reload; its generations and hashes do not establish a reload of the changed config"
      return 1
    fi
    pre=${pre#* }; post=${post#* }
  fi
  if ! [ "${post%% *}" -gt "${pre%% *}" ]; then
    RELOAD_ERR="the server did not load its config again (generation ${pre%% *} -> ${post%% *})"
    return 1
  fi
  if [ "$1" = 1 ] && [ -z "${post#* }" ]; then
    RELOAD_ERR="the server reports no config after the reload (an empty config hash), so it did not load $INIT"
    return 1
  fi
  if [ "$1" = 1 ] && [ "${post#* }" = "${pre#* }" ]; then
    RELOAD_ERR="the server reloaded but its config hash did not change, so it does not read $INIT (a server started with --config, or with its own XDG_CONFIG_HOME)"
    return 1
  fi
  # A new generation says the server loaded a config again (a failed load counts too);
  # a new hash says it is not the config it had. Neither names the file it read.
  if [ "$1" = 1 ]; then
    step ok "config reloaded in the running Rex server (generation ${pre%% *} -> ${post%% *}, config hash changed)"
  else
    step ok "config reloaded in the running Rex server (generation ${pre%% *} -> ${post%% *})"
  fi
  RELOAD_STATE="the running Rex server loaded a new config (generation ${pre%% *} -> ${post%% *})"
  return 0
}

# Reloads when a server runs; $1 is 1 when init.lua changed. A failed status with the
# server's socket there proves nothing: a changed init.lua is then rolled back.
RELOAD_STATE="no Rex server was running"
reload_if_running() {
  case "$(server_state)" in
    running) reload_and_verify "$1" || fail_apply "$RELOAD_ERR" ;;
    none)
      RELOAD_STATE="no Rex server was running"
      step skip "no Rex server is running (no server socket); the change applies when Rex starts" ;;
    *)
      if [ "$1" = 1 ]; then
        fail_apply "cannot tell whether Rex is running: its socket $SERVER_SOCK exists but status failed. Check Rex and retry once its status is known"
      fi
      RELOAD_STATE="whether a Rex server runs could not be told"
      step skip "'rex server status' failed with a socket present; the installer did not rewrite init.lua and will not request a reload" ;;
  esac
}

# Refuse to apply the plan when the server state is already ambiguous.
# Keep the separate apply-time check: the server can change during the transaction.
preflight_server() {
  if [ "$1" = 1 ] && [ "$(server_state)" = unknown ]; then
    die "cannot tell whether Rex is running: its socket $SERVER_SOCK exists but status failed. Check Rex and retry once its status is known. $PLAN_NOT_APPLIED"
  fi
}

# --- install: apply -------------------------------------------------------------

init_will_change() { case "$INIT_PLAN" in convert|append|create|upgrade) return 0 ;; *) return 1 ;; esac; }

# Creates $CONF when it is missing; the rollback removes the folders it made (only
# when they are empty again).
apply_confdir() {
  local top="$CONF"
  if [ -d "$CONF" ]; then step skip "config folder exists: $CONF"; return 0; fi
  while [ ! -d "$(dirname "$top")" ]; do top=$(dirname "$top"); done
  UNDO_CONFDIR="$top"
  mkdir -p "$CONF" || fail_apply "cannot create $CONF"
  step ok "created $CONF"
}

apply_link() {
  local old bak
  case "$LINK_PLAN" in
    skip) step skip "module link already points at this checkout" ;;
    replace)
      old=$(readlink "$MODULE_LINK")
      [ "$old" = "$LINK_PLANNED" ] && [ -L "$MODULE_LINK" ] || fail_apply "$MODULE_LINK changed after this run planned its change; it was left as it is"
      UNDO_LINK="link:$old"
      swap_link "$MODULE_SRC" "$MODULE_LINK" || fail_apply "cannot replace the link $MODULE_LINK"
      step ok "module link replaced; it pointed at $old" ;;
    backup)
      # The backup is the planned copy, like init.lua's: never bytes read after the plan.
      same_bytes "$MODULE_LINK" "$PLAN_MODULE" || fail_apply "$MODULE_LINK changed after this run planned its change; it was left as it is"
      bak=$(backup_name "$MODULE_LINK")
      UNDO_LINK="copy:$bak"
      cp -p "$PLAN_MODULE" "$bak" || fail_apply "cannot back up $MODULE_LINK"
      UNDO_LINK="file:$bak"
      same_bytes "$MODULE_LINK" "$bak" || fail_apply "$MODULE_LINK changed while this run was replacing it; it was left as it is"
      swap_link "$MODULE_SRC" "$MODULE_LINK" || fail_apply "cannot create the link $MODULE_LINK"
      step ok "module file backed up to $bak; linked to $MODULE_SRC" ;;
    create)
      absent "$MODULE_LINK" || fail_apply "$MODULE_LINK appeared after this run planned its change; it was left as it is"
      UNDO_LINK="remove"
      swap_link "$MODULE_SRC" "$MODULE_LINK" || fail_apply "cannot create the link $MODULE_LINK"
      step ok "module linked: $MODULE_LINK -> $MODULE_SRC" ;;
  esac
}

apply_init() {
  local bak expect
  case "$INIT_PLAN" in
    unchanged) step skip "init.lua already has the Prism-managed setup stanza (left as is)" ;;
    foreign) step skip "init.lua already loads pane-theme through lines that are not managed by Prism (left as is; uninstall will keep them)" ;;
    convert|append|create|upgrade)
      if is_file "$PLAN_INIT"; then
        same_bytes "$INIT" "$PLAN_INIT" || fail_apply "$INIT no longer matches the file this run planned to replace; it was left as it is"
        bak=$(backup_name "$INIT")
        UNDO_INIT="copy:$bak"
        cp -p "$PLAN_INIT" "$bak" || fail_apply "cannot back up $INIT"
        expect="$bak"
      else
        absent "$INIT" || fail_apply "$INIT appeared after this run planned its change; it was left as it is"
        expect=-
      fi
      write_atomic "$CAND" "$INIT" "$expect"
      case $? in
        0) ;;
        2) undo_kept "$INIT" "${bak:-}"; fail_apply "$INIT changed before publication" ;;
        *) fail_apply "cannot write $INIT" ;;
      esac
      case "$INIT_PLAN" in
        convert) step ok "init.lua backed up to $bak; the bare setup line became the Prism-managed setup stanza" ;;
        upgrade) step ok "init.lua backed up to $bak; the Prism-managed setup stanza now loads the module under pcall" ;;
        append) step ok "init.lua backed up to $bak; appended the Prism-managed setup stanza" ;;
        create) step ok "created $INIT with the Prism-managed setup stanza" ;;
      esac ;;
  esac
}

# Bootstraps only the rendered plist, whether installed just now or already current.
start_new_job() {
  [ "$(observe_job)" = absent ] || fail_apply "launchd did not confirm the watcher label was clear before bootstrap; check 'launchctl print $DOMAIN/$LABEL'"
  same_bytes "$PLIST" "$RENDERED" || fail_apply "$PLIST changed before bootstrap; it was not loaded"
  JOB_STARTED=1
  start_job || fail_apply "launchctl bootstrap failed: $START_ERR"
}

# Sets WATCHER_STARTED=1 when it bootstrapped the job.
WATCHER_STARTED=0
apply_plist() {
  local bak tmp expect
  if [ "$PLIST_PLAN" = current ]; then
    same_bytes "$PLIST" "$RENDERED" || fail_apply "$PLIST changed after planning; it was left as it is"
    case "$(observe_job)" in
      loaded) step skip "watcher plist is current and loaded" ;;
      absent)
        start_new_job
        WATCHER_STARTED=1
        step ok "watcher plist was current but not loaded; bootstrapped" ;;
      unknown) fail_apply "cannot tell whether the watcher job is loaded; check 'launchctl print $DOMAIN/$LABEL'" ;;
    esac
    return 0
  fi
  mkdir -p "$AGENTS" || fail_apply "cannot create $AGENTS"
  tmp=$(mktemp "$AGENTS/.$LABEL.plist.tmp-XXXXXX") || fail_apply "cannot create a temp file in $AGENTS"
  track "$tmp"
  if ! cp "$RENDERED" "$tmp" || ! chmod 644 "$tmp"; then rm -f "$tmp"; fail_apply "cannot write a temp plist in $AGENTS"; fi
  stop_job prior || fail_apply "$STOP_ERR"
  if is_file "$PLAN_PLIST"; then
    bak=$(backup_name "$PLIST")
    UNDO_PLIST="copy:$bak"
    cp -p "$PLAN_PLIST" "$bak" || fail_apply "cannot back up $PLIST"
    expect="$bak"
    step ok "old plist backed up to $bak"
  else
    expect=-
  fi
  if ! holds "$PLIST" "$expect"; then
    UNDO_PLIST=""  # keep the planned backup, but don't claim the live plist
    undo_kept "$PLIST" "${bak:-}"
    fail_apply "$PLIST changed before publication"
  fi
  if [ "$expect" = - ]; then UNDO_PLIST=remove; else UNDO_PLIST="file:$bak"; fi
  mv -f "$tmp" "$PLIST" || fail_apply "cannot write $PLIST"
  start_new_job
  WATCHER_STARTED=1
  step ok "watcher plist written and bootstrapped: $PLIST"
}

# The installed files, checked in a private copy; then a reload when a server runs.
apply_config() {
  local changed=0
  if init_will_change; then changed=1; fi
  check_installed src || fail_apply "$POST_ERR"
  if ! check_registers_actions; then
    show_check
    fail_apply "'rex config check' on a copy of the installed $INIT failed or did not register the pane-theme actions (missing:$CHECK_MISSING)"
  fi
  step ok "rex config check passed on a copy of the installed config (the five pane-theme actions are registered)"
  reload_if_running "$changed"
}

# Runs after the install is checked and reloaded, outside the rollback: a failed
# restart does not undo a verified install; the run fails and says how to restart.
apply_kickstart() {
  if [ "$WATCHER_STARTED" = 1 ]; then
    step skip "watcher was just started with the new code"
  elif [ "$(observe_job)" = loaded ]; then
    if ! "$LAUNCHCTL" kickstart -k "$DOMAIN/$LABEL" >/dev/null 2>&1; then
      echo "error: the files are installed and a copy of the config passed rex config check ($RELOAD_STATE), but the watcher was not restarted (launchctl kickstart failed), so it may still run the previous module, or not run at all. Restart it with the Rex action 'Pane Theme: Restart Auto-Apply', or run: launchctl kickstart -k $DOMAIN/$LABEL" >&2
      exit 1
    fi
    step ok "watcher restarted to run the current module"
  else
    printf 'error: the files are installed and checked (%s), but the watcher is not confirmed loaded. Check launchctl print %s/%s; if absent, run the installer again.\n' \
      "$RELOAD_STATE" "$DOMAIN" "$LABEL" >&2
    exit 1
  fi
}

dry_install() {
  case "$LINK_PLAN" in
    skip) step dry "module link already points at this checkout" ;;
    replace) step dry "would replace the module link (now points at $(readlink "$MODULE_LINK")) with $MODULE_SRC" ;;
    backup) step dry "would move $MODULE_LINK to $(backup_name "$MODULE_LINK"), then link it to $MODULE_SRC" ;;
    create) step dry "would link $MODULE_LINK to $MODULE_SRC" ;;
  esac
  case "$INIT_PLAN" in
    unchanged) step dry "init.lua already has the Prism-managed setup stanza" ;;
    foreign) step dry "init.lua already loads pane-theme through lines not managed by Prism; would leave it" ;;
    convert) step dry "would back up init.lua to $(backup_name "$INIT") and turn the bare setup line into the Prism-managed setup stanza" ;;
    upgrade) step dry "would back up init.lua to $(backup_name "$INIT") and update the Prism-managed setup stanza to load the module under pcall" ;;
    append) step dry "would back up init.lua to $(backup_name "$INIT") and append the Prism-managed setup stanza" ;;
    create) step dry "would create $INIT with the Prism-managed setup stanza" ;;
  esac
  if [ "$PLIST_PLAN" = current ]; then
    step dry "watcher plist is current; would bootstrap it only if the job is not loaded"
  else
    [ -f "$PLIST" ] && step dry "would copy the old plist to $(backup_name "$PLIST")"
    step dry "would bootout $DOMAIN/$LABEL (if loaded, and wait until it is gone), write $PLIST, bootstrap $DOMAIN"
  fi
  step dry "would check $INIT with rex config check, then rex config reload if a server is running"
  step dry "would kickstart $DOMAIN/$LABEL if it is loaded"
}

cmd_install() {
  need_rex
  config_env_ok || die "$CONFIG_ENV_PROBLEM"
  [ "$DRY" = 1 ] && say "Prism dry run: the installer will not apply this plan. Config Lua can still change files."
  [ "$DRY" = 1 ] || take_lock
  say "Prism checkout: $REPO"
  say "Rex:      $REX"
  plan_link
  plan_init
  step ok "staged init.lua passes rex config check (the five pane-theme actions are registered)"
  plan_plist
  if init_will_change; then preflight_server 1; fi
  if [ "$DRY" = 1 ]; then dry_install; return 0; fi
  APPLYING=1
  apply_confdir
  apply_link
  apply_init
  apply_plist
  apply_config
  APPLYING=0
  apply_kickstart
  say "Module md5: $(md5 -q "$MODULE_SRC" 2>/dev/null || echo unknown)   checkout: $(git -C "$REPO" describe --always --dirty 2>/dev/null || echo unknown)"
}

# --- uninstall -------------------------------------------------------------------

link_points_into_repo() {
  local target
  [ -L "$MODULE_LINK" ] && target=$(readlink "$MODULE_LINK") || return 1
  link_target_into_repo "$target"
}

link_target_into_repo() {
  local t="$1" d
  [ -n "$t" ] || return 1
  case "$t" in /*) ;; *) t="$CONF/$t" ;; esac
  case "$t" in "$REPO"/*) return 0 ;; esac
  d=$(cd "$(dirname "$t")" 2>/dev/null && pwd -P) || return 1
  case "$d" in "$REPO"/*|"$REPO") return 0 ;; esac
  return 1
}

# The module link as a stage target: its live path when there is something there.
existing_link_target() {
  if [ -L "$MODULE_LINK" ] || [ -e "$MODULE_LINK" ]; then printf '%s' "$MODULE_LINK"; fi
}

# Batch grep over the private snapshot. grep 1 is a legitimate no-match result;
# propagate other failures through find, including failures after partial output.
scan_helper_refs() (
  cd "$SUPPORT" || exit 1
  export LC_ALL=C
  find . -type f -iname '*.lua' -exec /bin/bash -c '
    pattern=$1; shift
    grep -l -i -E -e "$pattern" "$@"
    case $? in 0|1) exit 0 ;; *) exit 2 ;; esac
  ' scan "$REF_RE" {} +
)

# Everything is decided before anything changes. Whether the config still needs
# pane-theme is decided on its own, before and apart from whether this checkout owns
# the link, because the watcher serves the module whichever checkout it comes from:
#   1. init.lua (rex-kit's lines removed) names pane-theme (keep=1), or another .lua
#      file of the config folder does (in a comment too: telling a comment from code
#      that runs later is not worth the risk); this catches a require inside an
#      action, which no check that loads the config runs;
#   2. otherwise the candidate is checked in a staged folder without the module link,
#      under the probe (PROBE_LUA), which sees a request made while the config loads.
# When the config still needs it, or the check cannot show it does not, the link
# (when ours), the plist and the job stay and only the stanza goes. Without Rex
# where that decision is needed, or if the candidate does not load, the installer
# does not apply the plan.
cmd_uninstall() {
  local bak refs files keep=0 change=0 link_removal=0 keep_reason="" old_link="" watcher=0
  config_env_ok || die "$CONFIG_ENV_PROBLEM"
  [ "$DRY" = 1 ] && say "Prism dry run: the installer will not apply this plan. Config Lua can still change files."
  [ "$DRY" = 1 ] || take_lock
  mk_stage
  CAND="$STAGE/init.cand"
  snapshot_plan
  if [ -L "$MODULE_LINK" ]; then
    old_link=$(readlink "$MODULE_LINK") || die "cannot read $MODULE_LINK. $PLAN_NOT_APPLIED"
  fi
  if [ -f "$PLAN_INIT" ]; then
    read_init_state "$PLAN_INIT"
    [ "$INIT_UNPARSED" = 0 ] || die_unparsed
    if [ "$INIT_INTACT" != 0 ] || [ "$INIT_OLD" != 0 ] || [ "$INIT_LEGACY" != 0 ]; then
      change=1
      init_awk strip "$PLAN_INIT" > "$CAND" || die "cannot stage init.lua"
    else
      cp "$PLAN_INIT" "$CAND" || die "cannot stage init.lua"
    fi
    # Any case: the module answers to any case of its name on a case-folding disk.
    refs=$(LC_ALL=C grep -n -i -E -e "$REF_RE" "$CAND")
    case $? in
      0) keep=1 ;;
      1) ;;
      *) die "cannot finish scanning the staged init.lua for pane-theme references. $PLAN_NOT_APPLIED" ;;
    esac
  else
    : > "$CAND"
  fi
  if [ "$change" = 1 ] && [ "${INIT_SEEN#link:}" != "$INIT_SEEN" ]; then
    die "$INIT is a symbolic link (to ${INIT_SEEN#link:}). This script replaces files by rename and would break the link. Remove the Prism-managed setup stanza from the file it points to by hand. $PLAN_NOT_APPLIED"
  fi
  require_job_state
  if [ -e "$PLIST" ] || [ -L "$PLIST" ] || [ "$JOB_STATE" = loaded ]; then watcher=1; fi
  if [ "$change" = 1 ] || [ "$watcher" = 1 ] || link_target_into_repo "$old_link"; then
    if [ -z "$REX" ]; then
      die "Rex was not found, so this script cannot check what the config still loads without the managed setup lines, the module link or the watcher. Install Rex (or set REX_BIN) and run again; to remove only the watcher by hand: launchctl bootout $DOMAIN/$LABEL, then move $PLIST away. $PLAN_NOT_APPLIED"
    fi
    if [ "$keep" = 0 ]; then
      stage_support
      files=$(scan_helper_refs) || die "cannot finish scanning staged Lua helpers for pane-theme references. $PLAN_NOT_APPLIED"
      if [ -n "$files" ]; then
        keep_reason="a file in $CONF names pane-theme (${files//$'\n'/, }), and code there may load it later"
      else
        stage_conf "$CAND" ""
        stage_probe
        run_check "$STAGED_INIT"
        if [ "$CHECK_RC" != 0 ]; then
          keep_reason="the config does not load without the module: something besides init.lua's own lines (a file it requires) still loads pane-theme"
        elif check_has rex_kit_wants_pane_theme; then
          keep_reason="the config still asks for pane-theme while it loads (a file it loads requires it, by a name it builds, through a path of its own, or under pcall)"
        elif ! check_has rex_kit_probe_ready; then
          keep_reason="the check could not show that the config no longer loads pane-theme"
        fi
      fi
    fi
    if [ "$keep" = 0 ] && [ -z "$keep_reason" ] && link_target_into_repo "$old_link"; then
      # The probe check above already loaded the candidate without the link.
      link_removal=1
    else
      stage_conf "$CAND" "$(existing_link_target)"
      run_check "$STAGED_INIT"
    fi
    if [ "$CHECK_RC" != 0 ]; then
      show_check
      die "init.lua would not load after this uninstall (rex config check failed). Fix the config by hand, then run again. $PLAN_NOT_APPLIED"
    fi
  fi
  preflight_server "$change"
  if [ -n "$keep_reason" ]; then
    step keep "watcher job, its plist and the module link stay: $keep_reason"
  elif [ "$keep" = 1 ]; then
    # The config still loads the module (and offers Restart Auto-Apply): its watcher stays.
    step keep "watcher job and its plist stay: init.lua still loads pane-theme through lines Prism does not manage"
  elif [ "$watcher" = 1 ]; then
    require_recoverable_job
    if ! is_file "$PLAN_PLIST" && ! absent "$PLIST"; then
      die "$PLIST was not planned as a regular plist; leave it in place and check it before retrying. $PLAN_NOT_APPLIED"
    fi
    if [ "$DRY" = 1 ]; then
      step dry "would bootout $DOMAIN/$LABEL"
      if [ -e "$PLIST" ] || [ -L "$PLIST" ]; then step dry "would move $PLIST to $(backup_name "$PLIST")"; fi
    else
      APPLYING=1
      stop_job prior || fail_apply "$STOP_ERR"
      if [ "$JOB_STOPPING" = 1 ]; then step ok "watcher stopped"; else step skip "no watcher job was loaded"; fi
      if is_file "$PLAN_PLIST"; then
        bak=$(backup_name "$PLIST")
        if ! same_bytes "$PLIST" "$PLAN_PLIST"; then
          # The old watcher may already be stopped. Save its planned plist for manual recovery.
          cp -p "$PLAN_PLIST" "$bak" || fail_apply "$PLIST changed and its planned bytes could not be saved to $bak"
          fail_apply "$PLIST changed before it could be moved; it was left as it is. The prior version is at $bak"
        fi
        UNDO_PLIST="moved:$bak"
        mv -n "$PLIST" "$bak" && same_bytes "$bak" "$PLAN_PLIST" || fail_apply "cannot move the planned $PLIST to $bak"
        step ok "plist moved to $bak"
      elif ! absent "$PLIST"; then
        fail_apply "$PLIST appeared after this run planned its change; it was left as it is"
      fi
    fi
  else
    step skip "no watcher plist and no loaded job"
  fi
  # The init.lua stanza (before the link, so a kept reference keeps its module).
  if [ "$keep" = 1 ]; then
    step keep "init.lua still has another reference to pane-theme that Prism does not manage; remove these lines by hand:"
    printf '%s\n' "$refs" | sed 's/^/           /'
  fi
  if [ "$change" = 1 ]; then
    bak=$(backup_name "$INIT")
    if [ "$DRY" = 1 ]; then
      step dry "would back up init.lua to $bak and remove the Prism-managed setup stanza"
    else
      APPLYING=1
      same_bytes "$INIT" "$PLAN_INIT" || fail_apply "$INIT no longer matches the file this run planned to replace; it was left as it is"
      UNDO_INIT="copy:$bak"
      cp -p "$PLAN_INIT" "$bak" || fail_apply "cannot back up $INIT"
      write_atomic "$CAND" "$INIT" "$bak"
      case $? in
        0) ;;
        2) undo_kept "$INIT" "${bak:-}"; fail_apply "$INIT changed before publication" ;;
        *) fail_apply "cannot write $INIT" ;;
      esac
      step ok "init.lua backed up to $bak; removed the Prism-managed setup stanza"
    fi
  else
    step skip "init.lua has no Prism-managed setup stanza to remove"
  fi
  # The module link.
  if [ "$keep" = 1 ]; then
    step keep "module link kept, because init.lua still loads it"
  elif [ -n "$keep_reason" ]; then
    step keep "module link kept"
  elif [ "$link_removal" = 1 ]; then
    if [ "$DRY" = 1 ]; then
      step dry "would remove the module link $MODULE_LINK"
    else
      if ! [ -L "$MODULE_LINK" ] || [ "$(readlink "$MODULE_LINK")" != "$old_link" ]; then
        # Before apply there are no installer changes to roll back.
        [ "$APPLYING" = 1 ] || die "$MODULE_LINK changed after this run planned its change; it was left as it is. $PLAN_NOT_APPLIED"
        undo_kept "$MODULE_LINK"
        fail_apply "$MODULE_LINK changed before removal"
      fi
      APPLYING=1
      UNDO_LINK="unlinked:$old_link"
      rm "$MODULE_LINK" || fail_apply "cannot remove $MODULE_LINK"
      step ok "module link removed"
    fi
  elif [ -L "$MODULE_LINK" ]; then
    step keep "module link points outside this checkout ($(readlink "$MODULE_LINK")); left as is"
  elif [ -e "$MODULE_LINK" ]; then
    step keep "$MODULE_LINK is a regular file, not this checkout's link; left as is"
  else
    step skip "no module link"
  fi
  # Check and reload the config.
  if [ -z "$REX" ]; then
    step skip "Rex was not found; the config was not reloaded"
  elif [ "$DRY" = 1 ]; then
    step dry "would run: rex config check on $INIT, then rex config reload if a server is running"
  else
    if [ "$link_removal" = 1 ]; then check_installed none; else check_installed keep; fi || fail_apply "$POST_ERR"
    if [ "$CHECK_RC" != 0 ]; then
      show_check
      fail_apply "'rex config check' failed on a copy of $INIT after the uninstall"
    fi
    step ok "rex config check passed on a copy of the config as left"
    reload_if_running "$change"
  fi
  APPLYING=0
  say ""
  say "Kept on purpose: $STORE_DIR (saved themes and favorites), the *.bak-* backup files"
  say "in $CONF, and everything of rex-workspaces. To delete the saved themes by hand:"
  say "  rm -r \"$STORE_DIR\""
  say "(and, from before 0.10.0, $STORE, if it is there)"
}

# --- status ------------------------------------------------------------------------

# This checkout's module alone, in a scratch folder, with an init.lua that sets it up
# without pcall: an offline check that says whether, and why not, it loads. Never
# runs the owner's init.lua. Sets CHECK_*.
check_module_alone() {
  mk_stage
  rm -rf "${STAGE:?}/module"
  mkdir "$STAGE/module" && printf '%s\n' "$OLD_SETUP_LINE" > "$STAGE/module/init.lua" && ln -s "$MODULE_SRC" "$STAGE/module/pane-theme.lua" || return 1
  run_check "$STAGE/module/init.lua"
}
# Why the last check_module_alone failed, in one line.
module_failure() {
  local msg
  if [ "$CHECK_RC" = 0 ]; then printf 'it loads but does not register:%s' "$CHECK_MISSING"; return 0; fi
  msg=$(printf '%s\n' "$CHECK_OUT" | LC_ALL=C sed -n 's/^ *"message": "\(.*\)",\{0,1\}$/\1/p' | head -n 1)
  printf '%s' "${msg:-rex config check failed}"
}

# Whether this checkout's module loads, by an offline `rex config check` of a scratch
# folder that holds only that module and an init.lua that sets it up without pcall.
# The managed line hides a module that fails to load; this is where it shows. The
# owner's init.lua is never evaluated (it may write files), and neither is a module
# the link takes from anywhere but this checkout.
module_load_line() {
  local m
  [ -L "$MODULE_LINK" ] || [ -e "$MODULE_LINK" ] || return 0
  if [ -z "$REX" ]; then say "Module load: not checked (Rex not found)"; return 0; fi
  m=$(resolve_file "$MODULE_LINK" 2>/dev/null)
  if [ ! -L "$MODULE_LINK" ] || [ "$m" != "$MODULE_SRC" ] || [ ! -f "$m" ]; then
    say "Module load: not checked (only this checkout's module is loaded, and the link does not lead to it)"
    return 0
  fi
  if ! check_module_alone; then
    say "Module load: not checked (cannot make a scratch folder)"
    return 0
  fi
  if check_registers_actions; then
    say "Module load: ok (the five pane-theme actions register)"
  else
    say "Module load: FAILS: $(module_failure). Rex starts without pane-theme until it is fixed."
  fi
}

# This is the caller's expected store, not an observation of the server or watcher.
# Keep the install/uninstall paths separate; only status uses the module's env rule.
status_store() {
  local legacy="$STORE" dir copy n prefix='' label='Store (caller):'
  if [ -n "${REX_PANE_THEME_STORE:-}" ]; then
    legacy="$REX_PANE_THEME_STORE"
    case "$legacy" in
      /*) ;;
      *) say "Store env:  REX_PANE_THEME_STORE is relative; processes in different working directories may use different stores." ;;
    esac
  else
    case "${XDG_CONFIG_HOME:-}" in /*) legacy="$XDG_CONFIG_HOME/rex/pane-themes.json" ;; esac
  fi
  dir="${legacy%.json}.d"
  if [ -d "$dir" ]; then
    # Follow symlinks before resolving '..', as Lua does when opening a file.
    # Count only entry files, not metadata or .tmp. Never print names or trust a partial count.
    if n=$(unset CDPATH; cd -P -- "$dir" 2>/dev/null && set -o pipefail &&
        find . -maxdepth 2 -path ./.tmp -prune -o -path './*/*' -type f -print0 2>/dev/null | tr -cd '\000' | wc -c | tr -d ' '); then
      say "$label $dir ($n entries)"
    else
      say "$label $dir (entry count unavailable)"
    fi
    [ -f "$legacy" ] || return 0
    copy="$dir/legacy-imported.json"
    if [ ! -e "$copy" ]; then
      say "            $legacy is there, but nothing was imported from it ($dir has no legacy-imported.json); the module ignores it"
    elif [ ! -f "$copy" ]; then
      say "            $legacy: cannot compare it with $copy (not a regular file)"
    else
      # For cmp a bare '-' means stdin even after '--'; Lua opens it as a file.
      case "$legacy" in /*) ;; *) prefix=./ ;; esac
      cmp -s -- "$prefix$legacy" "$prefix$copy"
      case $? in
        0) say "            $legacy is kept as it was imported (for older versions)" ;;
        1) say "            $legacy differs from what was imported; its later changes are ignored (written by an older pane-theme?)" ;;
        *) say "            $legacy: cannot compare it with $copy (unreadable?)" ;;
      esac
    fi
  elif [ -e "$dir" ] || [ -L "$dir" ]; then
    say "$label $dir (not a readable directory)"
  elif [ -f "$legacy" ]; then
    if n=$(set -o pipefail; wc -c 2>/dev/null < "$legacy" | tr -d ' '); then
      say "$label $legacy ($n bytes; the module imports it into $dir at first use with these settings)"
    else
      say "$label $legacy (byte size unavailable; expected store directory: $dir)"
    fi
  else
    say "$label none found ($dir)"
  fi
}

status_server() {
  local cfg hash
  if [ -z "$REX" ]; then
    say "Server:     unknown (Rex executable not found)"
    return 0
  fi
  case "$(server_state)" in
    running)
      cfg=$(server_config)
      if [ -n "$cfg" ]; then
        hash=${cfg#* }
        say "Server:     running (config generation ${cfg%% *}, aggregate config hash ${hash:-(empty)}; Rex does not report the loaded path)"
      else
        say "Server:     running (config metadata unavailable)"
      fi ;;
    none) say "Server:     absent (status failed and no local server socket was found)" ;;
    *) say "Server:     unknown (status failed, socket present at $SERVER_SOCK)" ;;
  esac
}

cmd_status() {
  local t v pid job
  say "Prism checkout:   $REPO ($(git -C "$REPO" describe --always --dirty 2>/dev/null || echo unknown))"
  if [ -n "$REX" ]; then
    v=$("$REX" --autostart=false version 2>/dev/null | head -n 1)
    if [ -n "$v" ]; then say "Rex:        $REX ($v)"; else say "Rex:        $REX (version unknown)"; fi
  else
    say "Rex:        not found (install it: $REX_URL)"
  fi
  config_env_ok || say "Config env: $CONFIG_ENV_PROBLEM"
  if [ -L "$MODULE_LINK" ]; then
    t=$(readlink "$MODULE_LINK")
    if link_points_into_repo; then
      say "Module:     link to $t (this checkout)"
    else
      say "Module:     link to $t (NOT this checkout)"
    fi
    [ -e "$MODULE_LINK" ] || say "            warning: the link target does not exist"
  elif [ -e "$MODULE_LINK" ]; then
    say "Module:     a regular file, not a link ($MODULE_LINK); run ./install.sh to link it"
  else
    say "Module:     not installed"
  fi
  module_load_line
  if [ ! -f "$INIT" ]; then
    say "init.lua:   missing ($INIT)"
  else
    read_init_state "$INIT"
    if [ "$INIT_UNPARSED" != 0 ]; then
      say "init.lua:   Prism cannot follow it (an unfinished string or comment, unbalanced blocks or brackets, a NUL byte, or a character it does not know), so managed setup lines cannot be identified"
    elif [ "$INIT_STRAY" != 0 ]; then
      say "init.lua:   has a Prism-managed setup stanza that was edited (fix it by hand)"
    elif [ "$INIT_OLD" != 0 ]; then
      say "init.lua:   loads pane-theme through the older form of the Prism-managed setup stanza (managed; ./install.sh updates it to load the module under pcall)"
    elif [ "$INIT_INTACT" != 0 ]; then
      say "init.lua:   loads pane-theme through the Prism-managed setup stanza (managed)"
    elif [ "$INIT_LEGACY" != 0 ]; then
      say "init.lua:   has the bare setup line of an older version (./install.sh converts it into the stanza)"
    elif LC_ALL=C grep -q -E -e "$REF_RE" "$INIT"; then
      say "init.lua:   refers to pane-theme through your own lines (not managed by Prism)"
    else
      say "init.lua:   does NOT load pane-theme"
    fi
  fi
  if [ ! -e "$PLIST" ] && [ ! -L "$PLIST" ]; then
    say "Plist:      missing ($PLIST)"
  elif [ -L "$PLIST" ]; then
    say "Plist:      a symbolic link (to $(readlink "$PLIST")); ./install.sh will not write through it"
  elif [ -z "$REX" ]; then
    say "Plist:      present (cannot compare without Rex)"
  else
    prepare_plist
    if cmp -s "$RENDERED" "$PLIST"; then
      say "Plist:      present, matches the template"
    else
      say "Plist:      present, differs from the template (./install.sh will update it)"
    fi
  fi
  # Keep registration, state and PID tied to one reply. As in observe_job,
  # 113 means absent; do not interpret any output from a failed query.
  job=$("$LAUNCHCTL" print "$DOMAIN/$LABEL" 2>/dev/null)
  case $? in
    0)
      say "launchd:    loaded"
      printf '%s\n' "$job" | grep -E '^[[:space:]]*(state|pid) =' | head -n 2 | sed 's/^[[:space:]]*/            /'
      pid=$(printf '%s\n' "$job" | LC_ALL=C sed -n 's/^[[:space:]]*pid = \([0123456789][0123456789]*\)$/\1/p' | head -n 1)
      if [ -n "$pid" ]; then
        say "Watcher:    running, pid $pid (the launchd job $LABEL)"
      else
        say "Watcher:    the job is loaded but has no process right now"
      fi ;;
    113)
      say "launchd:    not loaded"
      say "Watcher:    not running" ;;
    *)
      say "launchd:    unknown (could not query the job)"
      say "Watcher:    unknown" ;;
  esac
  status_server
  status_store
  if [ -f "$LOGFILE" ]; then
    say "Log tail ($LOGFILE):"
    tail -n 3 "$LOGFILE" | sed 's/^/            /'
  else
    say "Log:        none yet ($LOGFILE)"
  fi
}

# --- arguments ---------------------------------------------------------------
CMD=""
WITH_RW=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY=1 ;;
    --with-rex-workspaces) WITH_RW=1 ;;
    install|status|uninstall)
      [ -z "$CMD" ] || { echo "error: more than one command ($CMD, $1)" >&2; exit 2; }
      CMD="$1" ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
if [ "$WITH_RW" = 1 ]; then
  echo "error: --with-rex-workspaces was removed; Prism does not install rex-workspaces." >&2
  exit 2
fi
[ -n "$CMD" ] || CMD=install
[ "$(uname)" = "Darwin" ] || die "The Prism installer is for macOS (launchd, plutil)."
case "$BOOTOUT_WAIT" in ""|*[!0123456789]*) die "REX_KIT_BOOTOUT_WAIT must be a whole number of seconds" ;; esac
if [ "$DRY" = 1 ] && [ "$CMD" = status ]; then
  echo "error: --dry-run only works with install or uninstall" >&2; exit 2
fi
compute_roots
REX=$(find_rex)
guard_sandbox

case "$CMD" in
  install) cmd_install ;;
  status) cmd_status ;;
  uninstall) cmd_uninstall ;;
esac
