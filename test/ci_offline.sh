#!/bin/bash
# Strict offline gate. The normal runner intentionally allows skipped tests.
set -euo pipefail

fail() { printf 'CI gate: %s\n' "$*" >&2; exit 1; }

here=$(CDPATH='' cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

check_log() {
  local expected_cases
  expected_cases=$(/bin/bash "$here/module_logic.sh" --list-cases) || fail 'could not list ordinary module logic cases'
  # Match the individual suites' results inside the runner's section markers.
  LC_ALL=C PRISM_EXPECTED_CASES="$expected_cases" /usr/bin/awk '
    function fail(message) { print "CI gate: " message; bad = 1 }
    BEGIN {
      manifest = ENVIRON["PRISM_EXPECTED_CASES"]
      if (manifest == "") fail("empty ordinary module logic manifest")
      count = split(manifest, names, "\n")
      for (i = 1; i <= count; i++) {
        name = names[i]
        if (name !~ /^[a-z0-9_]+$/ || name == "apply_stopped_tty" || name == "apply_real_tty")
          fail("invalid ordinary module logic case in manifest: " name)
        else if (name in expected) fail("duplicate ordinary module logic case in manifest: " name)
        else expected[name] = 1
      }
      if (bad) { invalid_manifest = 1; exit 1 }
      file[1] = "install_test.sh"
      file[2] = "module_logic.sh"
      file[3] = "module_check.sh"
      file[4] = "freebsd_test.sh"
      disabled = "SKIP live smoke: it creates a session on the running server and writes the real store. Run it with REX_KIT_LIVE_SMOKE=1."
    }
    /^=== / {
      suite++
      if (open || finished || $0 != "=== " file[suite]) fail("unexpected suite marker: " $0)
      open = 1
      next
    }
    /^PASS  / {
      if (!open || $0 != "PASS  " file[suite]) fail("unexpected suite marker: " $0)
      open = 0
      completed++
      next
    }
    $0 == "all test files passed" {
      if (open || completed != 4) fail("runner finished without all four suites")
      finished++
      next
    }
    /^[[:space:]]*SKIP([[:space:]:]|$)/ {
      if (open && suite == 3 && $0 == disabled) disabled_count++
      else fail("unexpected skip: " $0)
      next
    }
    /^[[:space:]]*FAIL([[:space:]:]|$)/ { fail("test failure: " $0); next }
    /^install_test:/ {
      if (open && suite == 1 && /^install_test: [1-9][0-9]* passed, 0 failed$/) installer++
      else fail("invalid installer summary: " $0)
      next
    }
    open && suite == 2 && /^ok    / {
      if ($0 !~ /^ok    [a-z0-9_]+$/) {
        fail("invalid module logic pass: " $0)
        next
      }
      logic_passes++
      if ($2 == "apply_stopped_tty") stopped_tty++
      else if ($2 == "apply_real_tty") real_tty++
      else if (!($2 in expected)) fail("unexpected ordinary module logic case: " $2)
      else if (++seen[$2] > 1) fail("duplicate ordinary module logic case: " $2)
      next
    }
    /^module_logic: [0-9]+ passed,/ {
      if (open && suite == 2 && /^module_logic: [1-9][0-9]* passed, 0 failed, 0 skipped$/ && $2 == logic_passes) logic++
      else fail("invalid module logic summary: " $0)
      next
    }
    /^module_check:/ {
      if (open && suite == 3 && /^module_check: [1-9][0-9]* passed, 0 failed$/) load++
      else fail("invalid module load summary: " $0)
      next
    }
    open && suite == 4 && $0 == "PASS: FreeBSD watcher contract (fixture only; no native service run)" { freebsd++ }
    END {
      if (invalid_manifest) exit 1
      if (suite != 4 || completed != 4 || finished != 1) fail("runner must report all four suites and complete once")
      if (installer != 1) fail("missing or repeated successful installer summary")
      if (logic != 1) fail("missing or repeated successful module logic summary")
      if (load != 1) fail("missing or repeated successful module load summary")
      if (stopped_tty != 1 || real_tty != 1) fail("both PTY cases must pass exactly once")
      for (name in expected) if (!(name in seen)) missing++
      if (missing) fail("missing ordinary module logic cases: " missing)
      if (disabled_count != 1) fail("the live smoke must be explicitly disabled once")
      if (freebsd != 1) fail("the FreeBSD fixture must pass exactly once")
      if (bad) exit 1
    }
  ' < "$1" >&2 || return 1
  printf '%s\n' 'CI gate: required offline suites passed'
}

# Log-only entry point for regression fixtures. Reads the case list without running Rex or any cases.
if [ "${1:-}" = --check-log ]; then
  [ "$#" -eq 2 ] || fail 'usage: ci_offline.sh --check-log LOG'
  check_log "$2"
  exit 0
fi

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || fail 'usage: ci_offline.sh /absolute/path/to/rex [expected-version]'
case "$1" in /*) ;; *) fail 'Rex path must be absolute' ;; esac
[ -f "$1" ] && [ -x "$1" ] || fail 'not an executable Rex file'

base=${TMPDIR:-/tmp}
case "$base" in /*) ;; *) fail 'TMPDIR must be absolute' ;; esac
work=$(/usr/bin/mktemp -d "${base%/}/prism-ci-XXXXXX")
trap '/bin/rm -rf -- "$work"' EXIT

# The installer skips its differently-cased path fixture on a case-sensitive volume.
/bin/mkdir "$work/tmp"
: > "$work/tmp/prism-case-probe"
[ -f "$work/tmp/PRISM-CASE-PROBE" ] || fail 'test temp volume must be case-insensitive for installer coverage'

# install_test.sh probes app helper paths, not REX_BIN. Point the private app
# helper at the supplied CLI. A symlink also works with a locally installed,
# signed Rex.app binary that cannot be copied out of its bundle.
rex="$work/home/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
/bin/mkdir -p "${rex%/*}"
/bin/ln -s "$1" "$rex"

isolated() {
  # In particular, do not inherit live smoke, PT_CASES, PT_MODULE_DIR or REX_* overrides.
  /usr/bin/env -i HOME="$work/home" TMPDIR="$work/tmp" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@"
}

for script in "$here/../install.sh" "$here/"*.sh; do
  isolated /bin/bash -n "$script"
done
isolated /bin/bash "$here/ci_guard_test.sh"
version=$(isolated "$rex" --autostart=false version) || fail 'Rex runtime version check failed'
[ -n "$version" ] || fail 'Rex runtime returned no version'
if [ "$#" -eq 2 ] && [ "${version%%$'\n'*}" != "rex $2" ]; then
  fail "expected Rex $2; got ${version%%$'\n'*}"
fi
printf '%s\n' "$version"
isolated REX_BIN="$rex" /bin/bash "$here/run.sh" 2>&1 | /usr/bin/tee "$work/run.log" || fail 'offline runner or log capture failed'
check_log "$work/run.log"
