#!/bin/bash
# A green runner summary and both PTYs do not prove the ordinary cases ran.
set -euo pipefail
here=$(CDPATH='' cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

if output=$(/bin/bash "$here/ci_offline.sh" --check-log /dev/stdin 2>&1 <<'LOG'
=== install_test.sh
install_test: 1 passed, 0 failed
PASS  install_test.sh
=== module_logic.sh
ok    apply_stopped_tty
ok    apply_real_tty
module_logic: 2 passed, 0 failed, 0 skipped
PASS  module_logic.sh
=== module_check.sh
SKIP live smoke: it creates a session on the running server and writes the real store. Run it with REX_KIT_LIVE_SMOKE=1.
module_check: 1 passed, 0 failed
PASS  module_check.sh
=== freebsd_test.sh
PASS: FreeBSD watcher contract (fixture only; no native service run)
PASS  freebsd_test.sh
all test files passed
LOG
); then
  printf '%s\n' 'CI guard test: accepted a PTY-only log' "$output" >&2
  exit 1
fi
case "$output" in
  'CI gate: missing ordinary module logic cases: '*) printf '%s\n' 'CI guard test: rejected a PTY-only log' ;;
  *) printf '%s\n' 'CI guard test: rejected the PTY-only log for an unexpected reason' "$output" >&2; exit 1 ;;
esac
