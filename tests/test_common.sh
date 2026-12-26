#!/bin/sh
# Unit/mock tests for lib/common.sh.

TEST_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$TEST_DIR/mocks/test_helpers.sh"

LIB_COMMON="$REPO_ROOT/lib/common.sh"
if [ ! -f "$LIB_COMMON" ]; then
  printf 'FAIL: %s not found\n' "$LIB_COMMON" >&2
  exit 1
fi

# ── Test 1: Config validation & invalid value sanitization ─────────
begin_test "common: config.conf load & invalid value sanitization"
setup_sandbox
MODDIR="$TEST_SANDBOX/mod"
mkdir -p "$MODDIR"
cat > "$MODDIR/config.conf" <<'EOF'
TIMEOUT=120
POLL_INTERVAL=abc
REFRESH_REAPPLY_INTERVAL=1
HEARTBEAT_INTERVAL=600
SCENARIO_B_SCAN_INTERVAL=30
MAX_LOG_SIZE=100
REFRESH_RATE=60
DISPLAY_WIDTH=1600
DISPLAY_HEIGHT=2560
STOP_USER_TIMEOUT=20
STOP_VERIFY_TIMEOUT=15
SWITCH_VERIFY_TIMEOUT=15
BOOT_SETTLE_SECS=10
ALLOW_STOP_GUEST=9
DRY_RUN=1
EOF
. "$LIB_COMMON"
load_config "$MODDIR/config.conf"
if assert_eq "$TIMEOUT" "120" "valid TIMEOUT should be preserved" && \
   assert_eq "$POLL_INTERVAL" "5" "non-numeric POLL_INTERVAL should revert to 5" && \
   assert_eq "$REFRESH_REAPPLY_INTERVAL" "30" "below-min REFRESH_REAPPLY_INTERVAL should revert to 30" && \
   assert_eq "$MAX_LOG_SIZE" "65536" "below-min MAX_LOG_SIZE should revert to 65536" && \
   assert_eq "$ALLOW_STOP_GUEST" "0" "invalid boolean ALLOW_STOP_GUEST should revert to 0" && \
   assert_eq "$DRY_RUN" "1" "valid DRY_RUN=1 should be preserved" && \
   assert_file_contains "$LOGFILE" "WARN" "invalid config values should emit WARN"; then
  pass_test
fi
teardown_sandbox

# ── Test 2: Multi-generation log rotation (.1, .2, .3) ────────────
begin_test "common: log_msg multi-generation rotation (.1 .2 .3)"
setup_sandbox
. "$LIB_COMMON"
MAX_LOG_SIZE=4096
pad="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
i=0
while [ "$i" -lt 100 ]; do
  log_msg "INFO" "Rotation test payload line $i $pad"
  i=$((i + 1))
done
if assert_file_exists "$LOGFILE" "active logfile must exist" && \
   assert_file_exists "${LOGFILE}.1" "archive .1 must exist" && \
   assert_file_exists "${LOGFILE}.2" "archive .2 must exist" && \
   assert_file_exists "${LOGFILE}.3" "archive .3 must exist"; then
  if [ ! -f "${LOGFILE}.4" ]; then
    pass_test
  else
    fail_test "archive .4 must not exist (max 3 generations)"
  fi
fi
teardown_sandbox

# ── Test 3: Throttled warning helper ──────────────────────────────
begin_test "common: should_log_throttled rate limiting"
setup_sandbox
. "$LIB_COMMON"
printf '1000.00 500.00\n' > "$PROC_UPTIME"
r1=1; should_log_throttled "policy_warn_2" 60 && r1=0
r2=1; should_log_throttled "policy_warn_2" 60 && r2=0
printf '1065.00 500.00\n' > "$PROC_UPTIME"
r3=1; should_log_throttled "policy_warn_2" 60 && r3=0
if assert_eq "$r1" "0" "first throttled check must allow logging" && \
   assert_eq "$r2" "1" "immediate repeat within 60s must suppress logging" && \
   assert_eq "$r3" "0" "check after 65s elapsed must allow logging again"; then
  pass_test
fi
teardown_sandbox

# ── Test 4: Monotonic boottime clock (/proc/uptime) ───────────────
begin_test "common: get_boottime_secs reads PROC_UPTIME monotonically"
setup_sandbox
. "$LIB_COMMON"
printf '104206.43 500.00\n' > "$PROC_UPTIME"
t1=$(get_boottime_secs)
printf '105345.53 500.00\n' > "$PROC_UPTIME"
t2=$(get_boottime_secs)
if assert_eq "$t1" "104206" "boottime should parse integer seconds" && \
   assert_eq "$t2" "105345" "boottime should advance across suspend"; then
  pass_test
fi
teardown_sandbox

# ── Test 5: Singleton lock (stale PID recovery + active lock reject) ─
begin_test "common: acquire_singleton_lock & release_singleton_lock"
setup_sandbox
. "$LIB_COMMON"
lock_file="$RUN_DIR/test_daemon.lock"
pid_file="$RUN_DIR/test_daemon.pid"

# Stale PID file should be recovered
printf '999999\n' > "$pid_file"
acquire_singleton_lock "$lock_file" "$pid_file"
rc_stale=$?
if assert_eq "$rc_stale" "0" "stale PID file should be replaced cleanly"; then
  # Invoke a separate sh process to test duplicate lock rejection
  sh -c '. "$1"; acquire_singleton_lock "$2" "$3" && exit 42 || exit 1' _ "$LIB_COMMON" "$lock_file" "$pid_file"
  rc_dup=$?
  release_singleton_lock "$lock_file" "$pid_file"
  if [ "$rc_dup" -ne 42 ]; then
    pass_test
  else
    fail_test "duplicate lock acquisition should not succeed while holder is active"
  fi
fi
teardown_sandbox

report_results "test_common"
