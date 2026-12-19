#!/bin/bash
# Runs every test file; exits 0 only when all pass. Only sandboxed tests run by default:
# the live smoke in module_check.sh needs REX_KIT_LIVE_SMOKE=1. A test that prints SKIP lines
# still counts as passed (the skip says why).
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
failed=0
for t in install_test.sh module_logic.sh module_check.sh freebsd_test.sh; do
  echo "=== $t"
  /bin/bash "$HERE/$t"
  rc=$?
  if [ "$rc" = 0 ]; then echo "PASS  $t"; else echo "FAIL  $t (exit $rc)"; failed=$((failed + 1)); fi
  echo
done
if [ "$failed" = 0 ]; then echo "all test files passed"; else echo "$failed test file(s) failed"; fi
[ "$failed" = 0 ]
