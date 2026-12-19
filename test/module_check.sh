#!/bin/bash
# Checks lua/pane-theme.lua against a real Rex.
#   (a) load check, needs no server: Rex loads a throwaway config that requires the
#       module through a symlink (as the installer links it) and must report the
#       five actions; a deliberately broken module must be refused (negative control).
#       Rex embeds Lua 5.1 and this Mac has no lua or luac, so `rex config check` is
#       the syntax and load check.
#   (b) live smoke, only with REX_KIT_LIVE_SMOKE=1 and a running Rex server: a
#       throwaway session gets a theme from the pane_theme action (the result must say
#       "remembered" and carry no "note"); the exact entry bytes must then be the
#       requested theme id plus one newline. The theme is reset (it must say
#       "forgotten"), and the session is killed. An existing block entry is never
#       intentionally replaced. Every command's exit status is
#       checked; the kill is confirmed by listing sessions by full id; an interrupt
#       resets the pane before the session is killed. The store folder is found by
#       the module's own rule (REX_PANE_THEME_STORE, else an absolute
#       XDG_CONFIG_HOME, else HOME/.config, plus /rex/pane-themes.json, with .json
#       replaced by .d) in THIS script's environment, so run the smoke in the same
#       environment as the Rex server. Its entries (names and values; temp files
#       left out) must be unchanged when it existed, and free of the smoke's ids
#       either way; a store that did not exist and now exists without those ids is
#       accepted.
# Rex is found as install.sh finds it: $REX_BIN, PATH, then the Rex.app folders.
set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
REPO=$(dirname "$HERE")
MODULE="$REPO/lua/pane-theme.lua"
THEME="rex:abyssal-trench"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL: %s\n' "$1"; }
equal() { if [ "$2" = "$3" ]; then pass; else fail "$1 (expected '$3', got '$2')"; fi; }

find_rex() {
  local cand
  if [ -n "${REX_BIN:-}" ]; then [ -x "$REX_BIN" ] && printf '%s' "$REX_BIN"; return 0; fi
  cand=$(command -v rex 2>/dev/null)
  if [ -n "$cand" ] && [ -x "$cand" ]; then printf '%s' "$cand"; return 0; fi
  for cand in "$HOME/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex" \
              "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"; do
    if [ -x "$cand" ]; then printf '%s' "$cand"; return 0; fi
  done
  return 0
}

REX=$(find_rex)
if [ -z "$REX" ]; then
  echo "SKIP module_check: Rex is not installed (https://www.superlogical.com/rex/docs/installation)"
  exit 0
fi
rex() { "$REX" --autostart=false "$@"; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/rex-kit-test-XXXXXX") || { echo "cannot create a temp folder" >&2; exit 1; }
SMOKE_SESSION=""
SMOKE_ID=""
SMOKE_BLOCK=""
SMOKE_RESET_DONE=1
cleanup() {
  # Only what this run created: the pane's theme, the session by its id, the folder by its name.
  if [ -n "$SMOKE_SESSION" ] && [ "$SMOKE_RESET_DONE" = 0 ] && [ -n "$SMOKE_BLOCK" ]; then
    rex "do" -s "$SMOKE_SESSION" -b "$SMOKE_BLOCK" pane_theme theme=default --json >/dev/null 2>&1 \
      || echo "WARNING: could not reset the theme of $SMOKE_BLOCK"
  fi
  if [ -n "$SMOKE_SESSION" ]; then
    rex kill "$SMOKE_SESSION" >/dev/null 2>&1 || echo "WARNING: could not remove the throwaway session $SMOKE_SESSION; run: rex kill $SMOKE_SESSION"
  fi
  case "$(basename "$WORK")" in rex-kit-test-*) rm -rf "$WORK" ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- (a) load check -------------------------------------------------------------
echo "module_check (a): load check with $("$REX" version 2>/dev/null | head -n 1)"
mkdir -p "$WORK/good" "$WORK/bad" || exit 1
ln -s "$MODULE" "$WORK/good/pane-theme.lua"
printf 'require("pane-theme").setup{}\n' > "$WORK/good/init.lua"
out=$(REX_CONFIG="$WORK/good/init.lua" rex config check 2>&1)
equal "config check on the real module exits 0" "$?" "0"
names=$(REX_CONFIG="$WORK/good/init.lua" rex config check --json 2>/dev/null | LC_ALL=C sed -n -E 's/^      "name": "(pane_theme[a-z_]*|session_theme)",$/\1/p' | LC_ALL=C sort | tr '\n' ' ')
equal "config check registers the five pane-theme actions by name" "$names" "pane_theme pane_theme_favorite pane_theme_unfavorite pane_theme_watch_restart session_theme "
case "$out" in *"failed before it finished"*|*"stopped with an error"*) fail "config check reports an error in the module" ;; *) pass ;; esac

printf 'local x = = 1\nreturn { setup = function() end }\n' > "$WORK/bad/pane-theme.lua"
printf 'require("pane-theme").setup{}\n' > "$WORK/bad/init.lua"
REX_CONFIG="$WORK/bad/init.lua" rex config check >/dev/null 2>&1
rc=$?
if [ "$rc" != 0 ]; then pass; else fail "negative control: a module with a syntax error passed the config check"; fi

# --- (b) live smoke -----------------------------------------------------------------
echo "module_check (b): live smoke"
if [ "${REX_KIT_LIVE_SMOKE:-}" != 1 ]; then
  echo "SKIP live smoke: it creates a session on the running server and writes the real store. Run it with REX_KIT_LIVE_SMOKE=1."
elif ! rex server status >/dev/null 2>&1; then
  echo "SKIP live smoke: no Rex server is running"
elif ! rex actions 2>/dev/null | grep -q '^pane_theme '; then
  echo "SKIP live smoke: the running server has not loaded pane-theme (run ./install.sh first)"
else
  # The module's rule for where the store lives (lua/pane-theme.lua, store_path and
  # STORE_DIR): the legacy file's path with .json replaced by .d.
  if [ -n "${REX_PANE_THEME_STORE:-}" ]; then
    LEGACY="$REX_PANE_THEME_STORE"
  else
    case "${XDG_CONFIG_HOME:-}" in
      /*) LEGACY="$XDG_CONFIG_HOME/rex/pane-themes.json" ;;
      *) LEGACY="$HOME/.config/rex/pane-themes.json" ;;
    esac
  fi
  case "$LEGACY" in *.json) STORE="${LEGACY%.json}.d" ;; *) STORE="$LEGACY.d" ;; esac
  # Every entry of the store folder as "<path>=<hex of its bytes>", sorted; temp files
  # left out. Exits non-zero when any step fails (the listing, the sort, reading a
  # file), so a failure is never an empty snapshot. The list is one path per line:
  # the module never writes a newline in a name (it becomes %0A), and a file named so
  # by something else would not be listed exactly.
  canon() {
    local list sorted f hex
    list=$(cd "$1" && find . -path ./.tmp -prune -o -type f -print) || return 1
    sorted=$(printf '%s\n' "$list" | LC_ALL=C sort) || return 1
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      hex=$(od -An -tx1 -v "$1/$f") || return 1
      hex=$(printf '%s' "$hex" | tr -d ' \n') || return 1
      printf '%s=%s\n' "$f" "$hex" || return 1
    done <<EOF_LIST
$sorted
EOF_LIST
  }
  # The store's file name for a key (lua/pane-theme.lua, encode_key).
  enc() {
    local LC_ALL=C s="$1" out="" c i byte
    for ((i = 0; i < ${#s}; i++)); do
      c=${s:i:1}
      case "$c" in
        [abcdefghijklmnopqrstuvwxyz0123456789_-]) out="$out$c" ;;
        *)
          # Bash 3.2 can interpret a high byte as signed; Lua encodes it unsigned.
          printf -v byte '%d' "'$c"
          out="$out$(printf '%%%02X' "$((byte & 255))")" ;;
      esac
    done
    printf '%s' "$out"
  }
  smoke_pane() {
    local block="$1" entry applied reset rc
    entry="$STORE/panes/$(enc "$block")"
    if [ -e "$entry" ] || [ -L "$entry" ]; then
      fail "the throwaway block already has a store entry; leaving it untouched"
      return
    fi
    SMOKE_BLOCK="$block"
    SMOKE_RESET_DONE=0
    applied=$(rex "do" -s "$SMOKE_SESSION" -b "$block" pane_theme "theme=$THEME" --json 2>&1)
    rc=$?
    if [ "$rc" != 0 ]; then fail "pane_theme exited $rc: $applied"; else
      case "$applied" in *"\"applied\": \"$THEME\""*) pass ;; *) fail "pane_theme did not report applied=$THEME: $applied" ;; esac
      case "$applied" in *"\"block_id\": \"$block\""*) pass ;; *) fail "pane_theme reported another block: $applied" ;; esac
      case "$applied" in *"\"remembered\": \"$block\""*) pass ;; *) fail "pane_theme did not report remembered=$block (the choice was not saved): $applied" ;; esac
      case "$applied" in *'"note"'*) fail "pane_theme reported a note (persistence failed?): $applied" ;; *) pass ;; esac
    fi
    # A clean final snapshot cannot tell whether Set ever persisted. Compare bytes
    # before Reset, including the newline. A failed assertion must still Reset.
    if [ -f "$entry" ] && [ ! -L "$entry" ] && printf '%s\n' "$THEME" > "$WORK/expected-theme" && cmp -s -- "$entry" "$WORK/expected-theme"; then
      pass
    else
      fail "Set did not leave a readable entry with the requested theme and one newline in the caller's store"
    fi
    reset=$(rex "do" -s "$SMOKE_SESSION" -b "$block" pane_theme theme=default --json 2>&1)
    rc=$?
    if [ "$rc" != 0 ]; then fail "reset to default exited $rc: $reset"; else
      SMOKE_RESET_DONE=1
      case "$reset" in *'"applied": "default"'*) pass ;; *) fail "reset to default failed: $reset" ;; esac
      case "$reset" in *"\"forgotten\": \"$block\""*) pass ;; *) fail "the reset did not report forgotten=$block: $reset" ;; esac
      case "$reset" in *'"note"'*) fail "the reset reported a note (persistence failed?): $reset" ;; *) pass ;; esac
    fi
  }
  before="absent"
  if [ -d "$STORE" ]; then
    before=$(canon "$STORE") || { fail "cannot read the store before the smoke; not running it"; before="unreadable"; }
  fi

  if [ "$before" != "unreadable" ]; then
    label="rex-kit-smoke-$$-$RANDOM"
    created=$(rex new "$label" --json 2>&1)
    rc=$?
    SMOKE_SESSION=$(printf '%s' "$created" | grep -o '"session_id": *"[^"]*"' | head -n 1 | sed 's/.*: *"\(.*\)"/\1/')
    SMOKE_ID="$SMOKE_SESSION"
    block=$(printf '%s' "$created" | grep -o '"block:[^"]*"' | head -n 1 | tr -d '"')
    if [ "$rc" != 0 ] || [ -z "$SMOKE_SESSION" ] || [ -z "$block" ]; then
      fail "could not create the throwaway session (exit $rc): $created"
    else
      smoke_pane "$block"
      # The session id stays in SMOKE_SESSION (the exit trap retries the kill)
      # until a successful listing by full id shows it gone.
      if rex kill "$SMOKE_SESSION" >/dev/null 2>&1; then pass; else fail "rex kill $SMOKE_SESSION failed; the session may still exist"; fi
      listed=$(rex ls -q --short=false 2>/dev/null)
      rc=$?
      if [ "$rc" != 0 ]; then
        fail "the session listing failed (exit $rc), so the deletion of $SMOKE_SESSION is not confirmed"
      elif printf '%s\n' "$listed" | grep -q -x -F "$SMOKE_SESSION"; then
        fail "the throwaway session $SMOKE_SESSION is still listed"
      else
        pass
        SMOKE_SESSION=""
      fi
    fi
    # The store: unchanged when it existed; free of the smoke's ids either way.
    if [ -d "$STORE" ]; then
      if ! after=$(canon "$STORE"); then fail "cannot read the store after the smoke"
      elif [ "$before" != "absent" ]; then equal "the store is unchanged after the smoke (or something else wrote it meanwhile)" "$after" "$before"
      else echo "  note: $STORE did not exist before the smoke and does now, without the smoke's ids"
      fi
      if [ -n "$SMOKE_ID" ] && printf '%s\n' "$after" | grep -q -F -e "$SMOKE_ID" -e "${block:-no-block}" \
          -e "$(enc "$SMOKE_ID")" -e "$(enc "${block:-no-block}")"; then
        fail "the store holds the smoke's session or block id"
      fi
    elif [ "$before" != "absent" ]; then
      fail "the store existed before the smoke and is gone now"
    else
      pass
    fi
  fi
fi

echo
echo "module_check: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
