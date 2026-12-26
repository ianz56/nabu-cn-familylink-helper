#!/bin/sh
# Shared POSIX sh test assertions and sandbox helpers for Lite-Nabu tests.

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
CURRENT_TEST=""
TEST_SANDBOX=""
ORIG_PATH="$PATH"

# Determine repository root relative to tests/mocks/
if [ -z "$REPO_ROOT" ]; then
  _th_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
  case "$_th_dir" in
    */tests/mocks) REPO_ROOT="${_th_dir%/tests/mocks}" ;;
    */tests) REPO_ROOT="${_th_dir%/tests}" ;;
    *) REPO_ROOT="$(pwd)" ;;
  esac
fi

setup_sandbox() {
  TEST_SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/nabu_test.XXXXXX")
  export TEST_SANDBOX
  export MOCK_STATE_DIR="$TEST_SANDBOX/mock_state"
  export MOCK_CALL_LOG="$TEST_SANDBOX/mock_calls.log"
  export RUN_DIR="$TEST_SANDBOX/run"
  export SYSFS_CPU_ROOT="$TEST_SANDBOX/sys/devices/system/cpu/cpufreq"
  export SYSFS_THERMAL_ROOT="$TEST_SANDBOX/sys/class/thermal"
  export SYSFS_GPU_DIR="$TEST_SANDBOX/sys/class/kgsl/kgsl-3d0"
  export SYSFS_BACKLIGHT_DIR="$TEST_SANDBOX/sys/class/backlight/panel0-backlight"
  export PROC_UPTIME="$TEST_SANDBOX/proc/uptime"
  export PROC_BOOT_ID="$TEST_SANDBOX/proc/sys/kernel/random/boot_id"
  export LOGFILE="$TEST_SANDBOX/test.log"
  export LOG_FILE="$TEST_SANDBOX/test.log"
  export DRY_RUN=0

  mkdir -p "$MOCK_STATE_DIR" "$MOCK_STATE_DIR/props" "$RUN_DIR" \
    "$SYSFS_CPU_ROOT" "$SYSFS_THERMAL_ROOT" "$SYSFS_GPU_DIR" \
    "$SYSFS_BACKLIGHT_DIR" "$TEST_SANDBOX/proc/sys/kernel/random"

  : > "$MOCK_CALL_LOG"
  : > "$MOCK_STATE_DIR/settings.db"
  printf '1000.00 500.00\n' > "$PROC_UPTIME"
  printf 'boot-id-test-0001\n' > "$PROC_BOOT_ID"
  printf '0\n' > "$MOCK_STATE_DIR/current_user"
  printf 'Awake\n' > "$MOCK_STATE_DIR/wakefulness"
  printf 'ON\n' > "$MOCK_STATE_DIR/screen_state"
  printf '1\n' > "$MOCK_STATE_DIR/props/sys.boot_completed"

  PATH="$REPO_ROOT/tests/mocks/bin:$ORIG_PATH"
  export PATH
}

teardown_sandbox() {
  PATH="$ORIG_PATH"
  export PATH
  unset LOG_FILE LOGFILE
  if [ -n "$TEST_SANDBOX" ] && [ -d "$TEST_SANDBOX" ]; then
    rm -rf "$TEST_SANDBOX"
  fi
  TEST_SANDBOX=""
}

begin_test() {
  CURRENT_TEST="$1"
  TESTS_RUN=$((TESTS_RUN + 1))
}

pass_test() {
  TESTS_PASSED=$((TESTS_PASSED + 1))
  printf '  [PASS] %s\n' "$CURRENT_TEST"
}

fail_test() {
  _reason="$1"
  TESTS_FAILED=$((TESTS_FAILED + 1))
  printf '  [FAIL] %s: %s\n' "$CURRENT_TEST" "$_reason" >&2
}

assert_eq() {
  _actual="$1"
  _expected="$2"
  _msg="${3:-expected '$_expected', got '$_actual'}"
  if [ "$_actual" = "$_expected" ]; then
    return 0
  fi
  fail_test "$_msg"
  return 1
}

assert_ne() {
  _actual="$1"
  _unexpected="$2"
  _msg="${3:-did not expect '$_unexpected'}"
  if [ "$_actual" != "$_unexpected" ]; then
    return 0
  fi
  fail_test "$_msg"
  return 1
}

assert_contains() {
  _haystack="$1"
  _needle="$2"
  _msg="${3:-expected output to contain '$_needle'}"
  case "$_haystack" in
    *"$_needle"*) return 0 ;;
    *) fail_test "$_msg"; return 1 ;;
  esac
}

assert_not_contains() {
  _haystack="$1"
  _needle="$2"
  _msg="${3:-did not expect output to contain '$_needle'}"
  case "$_haystack" in
    *"$_needle"*) fail_test "$_msg"; return 1 ;;
    *) return 0 ;;
  esac
}

assert_file_contains() {
  _file="$1"
  _needle="$2"
  _msg="${3:-expected '$_file' to contain '$_needle'}"
  if [ -f "$_file" ] && grep -F -q -- "$_needle" "$_file"; then
    return 0
  fi
  fail_test "$_msg"
  return 1
}

assert_file_not_contains() {
  _file="$1"
  _needle="$2"
  _msg="${3:-did not expect '$_file' to contain '$_needle'}"
  if [ ! -f "$_file" ]; then
    return 0
  fi
  if grep -F -q -- "$_needle" "$_file"; then
    fail_test "$_msg"
    return 1
  fi
  return 0
}

assert_file_exists() {
  _file="$1"
  _msg="${2:-expected file '$_file' to exist}"
  if [ -f "$_file" ]; then
    return 0
  fi
  fail_test "$_msg"
  return 1
}

report_results() {
  _suite="$1"
  printf '%s: %d run, %d passed, %d failed\n' "$_suite" "$TESTS_RUN" "$TESTS_PASSED" "$TESTS_FAILED"
  [ "$TESTS_FAILED" -eq 0 ]
}
