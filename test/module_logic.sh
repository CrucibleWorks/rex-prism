#!/bin/bash
# Runs the logic cases of lua/pane-theme.lua (test/module_logic.lua), each in its own
# `rex config check`, which loads a Lua file without a server. No Rex server, session,
# live store or real terminal is touched: the store is in a scratch folder (through
# REX_PANE_THEME_STORE, whose .json becomes the pane-themes.d folder), the server is faked, and the two tty cases write to
# pseudo-terminals that module_pty.py makes (skipped without python3).
#
# PT_MODULE_DIR=<folder> tests another copy of the module, for example the one before
# a fix. Its pane-theme.lua is copied into this run's scratch folder and loaded from
# there, so the store stays in the scratch folder even for a copy that ignores
# REX_PANE_THEME_STORE and keeps its store beside itself. Nothing in <folder> is
# written or removed.
#
# A case passes only when its rex exits 0 and prints "ok <case>"; one killed by the
# 15 s watchdog fails.
set -u

# Ordinary cases, in run order. The offline gate queries the same list.
CASES="no_prune_partial_listing no_prune_empty_listing block_created_list_error \
         session_loop_race session_created_late_panes watcher_apply_race watcher_writes_changed_policy watcher_label_after_lookup race_c01 race_c02 race_c03 race_c04 race_c05 race_c06 race_c07 race_c08 race_c09 race_c10 \
         race_c11 race_c12 race_c13 race_c14 race_c15 race_c16 race_c17 \
         guard_unreadable pane_action_race_before_save recovery_commits_last recovery_unready_pane \
         recovery_progress recovery_restored_after_gone recovery_gone_then_restored recovery_moved_window_once stale_progress_after_commit \
         recovery_unreadable_override recovery_unreadable_override_persists recovery_store_startup_retry \
         recovery_store_startup_bounded recovery_event_before_status event_before_status_applied \
         queued_event_after_startup_failure recovery_session_poll_exhausted recovery_block_poll_exhausted \
         recovery_new_session_gone queued_in_seed_block queued_in_seed_session queued_in_seed_recovery \
         queued_in_seed_retry queued_in_seed_store_failure \
         recovery_stalled_pane recovery_pane_gone recovery_session_gone recovery_other_not_found not_found_in_theme_name not_found_in_rpc_text \
         rpc_code_prefix rpc_code_prefix_alone rpc_code_envelope rpc_code_prose rpc_code_leading rpc_code_suffix \
         rpc_code_wrong_code rpc_code_envelope_inside \
         recovery_label_retry recovery_label_fails recovery_unresolved_theme recovery_failed_sweep key_encoding entry_kinds precedence \
         migrate_all_keys migrate_corrupt migrate_none migrate_race legacy_changed \
         migrate_killed case_distinct long_label value_bytes favorites_clock stale_cleanup stale_cleanup_newline favorites_overflow favorites_bound migrated_stamp_bound legacy_no_copy two_writers cache_store_repaired warnings_on_action_failure apply_short_lived_foreground apply_program_exited store_path args_nil \
         store_notice_selection store_notice_relative store_notice_pair store_notice_watch_once store_notice_results session_no_terminals \
         cache_follows_sources sources_warning sources_problems store_warnings pick_failure empty_entry_logged_once session_label_unread notices_interleaved remote_handoff remote_handoff_fails watch_restart \
         watch_restart_freebsd watch_restart_freebsd_launch_failure watch_restart_freebsd_exit_failure watch_restart_freebsd_forward \
         tab_save_forget tab_not_usable tab_other_block tab_key_encoding tab_view_failure tab_save_failure tab_saves_together \
         tab_session_clears tab_session_clear_failure tab_session_new_pane tab_picker \
         tab_reopen tab_precedence tab_split_no_spread tab_watcher_view_failure tab_detached_pane \
         tab_adopt_vs_pick tab_adopt_vs_default tab_adopt_vs_session tab_adopt_creates_only tab_adopt_keeps_other_choice tab_forget_clears_tab_first tab_adopt_failure \
         tab_label_after_lookup tab_recovery_after_adoption \
         tab_sync_start tab_sync_rename tab_sync_session_rename tab_sync_split_closed tab_sync_vs_pick tab_sync_vs_default \
         tab_sync_vs_session tab_sync_keeps_other_choice tab_forget_clears_tab_last tab_sync_unreadable tab_sync_view_failure tab_sync_remote tab_sync_queued \
         tab_split_forgets tab_split_default tab_split_default_alone tab_split_colored_closed tab_split_reopened \
         tab_restart_same_name tab_restart_old_name tab_restart_unread_name tab_restart_late \
         tab_take_back_pane tab_take_back_tab tab_adopt_changed tab_session_late_pane tab_session_listing_fails \
         tab_pane_events_storm tab_pane_events_last_wins tab_pane_events_detached \
         tab_split_detached_delays tab_float_save_close tab_float_usable tab_float_split tab_restart_queued"
if [ "${1:-}" = --list-cases ]; then
  set -f
  # shellcheck disable=SC2086  # split the list into case names, without globbing
  printf '%s\n' $CASES
  exit 0
fi

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
REPO=$(dirname "$HERE")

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
  echo "SKIP module_logic: Rex is not installed"
  exit 0
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/rex-kit-logic-XXXXXX") || { echo "cannot create a temp folder" >&2; exit 1; }
PTY_PIDS=""
cleanup() {
  local p
  for p in $PTY_PIDS; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  case "$(basename "$WORK")" in rex-kit-logic-*) rm -rf "$WORK" ;; esac
}
trap cleanup EXIT

if [ -n "${PT_MODULE_DIR:-}" ]; then
  [ -f "$PT_MODULE_DIR/pane-theme.lua" ] || { echo "no pane-theme.lua in $PT_MODULE_DIR" >&2; exit 1; }
  mkdir -p "$WORK/module" || exit 1
  cp "$PT_MODULE_DIR/pane-theme.lua" "$WORK/module/pane-theme.lua" || exit 1
  MODULE_DIR="$WORK/module"
  STORE="$WORK/module/pane-themes.json"
else
  MODULE_DIR="$REPO/lua"
  mkdir -p "$WORK/store" || exit 1
  STORE="$WORK/store/pane-themes.json"
fi
STORE_DIR="${STORE%.json}.d"
case "$STORE" in "$WORK"/*) ;; *) echo "the store must be inside $WORK" >&2; exit 1 ;; esac

PASS=0
FAIL=0
SKIP=0

# Runs one case; kills it after 15 s (a hung write would otherwise never return).
run_case() {
  local name=$1 out="$WORK/$1.out" pid n=0 rc killed=0
  shift
  ( cd "$WORK" || exit 1
    exec env "$@" PT_CASE="$name" PT_MODULE_DIR="$MODULE_DIR" PT_SCRATCH="$WORK" \
      REX_PANE_THEME_STORE="$STORE" PT_REX="$REX" PT_SELF="$HERE/module_logic.lua" \
      REX_CONFIG="$HERE/module_logic.lua" "$REX" --autostart=false config check >"$out" 2>&1 ) &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    n=$((n + 1))
    if [ "$n" -gt 150 ]; then
      kill "$pid" 2>/dev/null
      killed=1
      echo "error: killed after 15 s (hung)" >>"$out"
      break
    fi
    sleep 0.1
  done
  wait "$pid" 2>/dev/null
  rc=$?
  # The legacy file and its corrupt copies, the folder and its migrating copies (and the
  # other siblings a case makes).
  rm -rf "$STORE" "$STORE".* "$STORE_DIR" "$STORE_DIR".* 2>/dev/null
  [ "$rc" = 0 ] || echo "error: rex exited $rc" >>"$out"
  if [ "$killed" = 0 ] && [ "$rc" = 0 ] && grep -q -x -- "ok $name" "$out"; then
    PASS=$((PASS + 1))
    printf 'ok    %s\n' "$name"
    grep -- '^  note:' "$out"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  %s\n' "$name"
    grep -E -- '^(error|Error|FAIL)' "$out" | sed 's/^/        /'
  fi
}

# Starts a pseudo-terminal in MODE and sets PTY_CHILD to the pid of the process on it
# ("" when it did not start). Runs in this shell, never in a command substitution, so
# that cleanup knows the helper's pid.
start_pty() {
  local mode=$1 info="$WORK/pty-$1.pid" n=0
  PTY_CHILD=""
  python3 -I "$HERE/module_pty.py" "$mode" "$info" "$WORK/pty-$mode.capture" >/dev/null 2>&1 &
  PTY_PIDS="$PTY_PIDS $!"
  while [ ! -s "$info" ] && [ "$n" -lt 50 ]; do n=$((n + 1)); sleep 0.1; done
  [ -s "$info" ] && PTY_CHILD=$(cat "$info")
}

echo "module_logic: $("$REX" version 2>/dev/null | head -n 1), module in $MODULE_DIR"
# PT_CASES="<case> ..." runs only those (the two tty cases always run).
for c in ${PT_CASES:-$CASES}; do
  run_case "$c"
done

if command -v python3 >/dev/null 2>&1 && python3 -I -c 'import pty, termios' >/dev/null 2>&1; then
  start_pty stopped
  if [ -n "$PTY_CHILD" ]; then run_case apply_stopped_tty PT_XOFF_PID="$PTY_CHILD"
  else SKIP=$((SKIP + 1)); echo "SKIP  apply_stopped_tty: no pseudo-terminal"; fi
  start_pty read
  if [ -n "$PTY_CHILD" ]; then run_case apply_real_tty PT_READ_PID="$PTY_CHILD" PT_READ_CAPTURE="$WORK/pty-read.capture"
  else SKIP=$((SKIP + 1)); echo "SKIP  apply_real_tty: no pseudo-terminal"; fi
else
  SKIP=$((SKIP + 2))
  echo "SKIP  apply_stopped_tty, apply_real_tty: python3 is not available"
fi

echo "module_logic: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" = 0 ]
