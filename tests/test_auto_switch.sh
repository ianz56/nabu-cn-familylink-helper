#!/bin/sh
# End-to-end & mock tests for auto_switch.sh (Scenario A, Scenario B, display precedence, timer cancel, 60Hz gating).

TEST_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$TEST_DIR/mocks/test_helpers.sh"
. "$TEST_DIR/mocks/sysfs_fixtures.sh"

AUTO_SWITCH="$REPO_ROOT/auto_switch.sh"
if [ ! -f "$AUTO_SWITCH" ] || [ ! -f "$REPO_ROOT/lib/common.sh" ]; then
  printf 'FAIL: auto_switch.sh or lib/common.sh not found\n' >&2
  exit 1
fi

setup_mod_sandbox() {
  _dry="$1"
  _timeout="${2:-30}"
  setup_sandbox
  setup_cpu_policies_nonstandard
  setup_thermal_zones_fixture
  setup_gpu_fixture

  MODDIR="$TEST_SANDBOX/mod"
  mkdir -p "$MODDIR/lib"
  cp "$REPO_ROOT/auto_switch.sh" "$MODDIR/auto_switch.sh"
  cp "$REPO_ROOT/lib/"*.sh "$MODDIR/lib/"

  cat > "$MODDIR/config.conf" <<EOF
TIMEOUT=$_timeout
POLL_INTERVAL=5
REFRESH_REAPPLY_INTERVAL=30
HEARTBEAT_INTERVAL=600
SCENARIO_B_SCAN_INTERVAL=5
MAX_LOG_SIZE=65536
REFRESH_RATE=60
DISPLAY_WIDTH=1600
DISPLAY_HEIGHT=2560
STOP_USER_TIMEOUT=5
STOP_VERIFY_TIMEOUT=3
SWITCH_VERIFY_TIMEOUT=3
BOOT_SETTLE_SECS=0
ALLOW_STOP_GUEST=0
DRY_RUN=$_dry
EOF

  cat > "$MOCK_STATE_DIR/users_list_v" <<'EOF'
2 users:
  0: id=0, name=Primary, type=full.SYSTEM, flags=ADMIN|FULL|INITIALIZED|MAIN|PRIMARY|SYSTEM (running) (current) (visible)
  1: id=10, name=Second, type=full.SECONDARY, flags=ADMIN|FULL|INITIALIZED|PRIMARY (profile-owner)
EOF

  export MOCK_SLEEP_ADVANCE_UPTIME=1
  export MOCK_SLEEP_STEP_SECS=20
  export MOCK_SLEEP_COUNT_FILE="$TEST_SANDBOX/sleep_count"
  export AUTO_SWITCH_MAX_LOOPS=3
  unset MOCK_SLEEP_MAX_CALLS LOG_FILE LOGFILE
}

# ── Test 1: Scenario A (live, DOZING + deep suspend uptime jump) ──
begin_test "auto_switch: Scenario A live (DOZING -> switch 0 -> 60Hz -> stop User 10 STOPPED)"
setup_mod_sandbox 0 30
printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
printf 'Dozing\n' > "$MOCK_STATE_DIR/wakefulness"
# Also trigger thermal Tier 2 while on User 10 to verify restore before switch
printf '38500\n' > "$SYSFS_THERMAL_ROOT/thermal_zone12/temp"

sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
cur_after=$(cat "$MOCK_STATE_DIR/current_user")
u10_after=$(cat "$MOCK_STATE_DIR/user_state_10")
p8_after=$(cat "$SYSFS_CPU_ROOT/policy8/scaling_max_freq")

if assert_eq "$cur_after" "0" "Scenario A must switch to User 0" && \
   assert_eq "$u10_after" "STOPPED" "Scenario A must verify User 10 STOPPED" && \
   assert_eq "$p8_after" "2956800" "Scenario A must restore CPU frequencies" && \
   assert_file_contains "$MOCK_CALL_LOG" "switch-user 0" "must invoke switch-user 0" && \
   assert_file_contains "$MOCK_CALL_LOG" "stop-user" "must invoke stop-user"; then
  pass_test
fi
teardown_sandbox

# ── Test 2: Scenario A (DRY_RUN=1) ────────────────────────────────
begin_test "auto_switch: Scenario A DRY_RUN=1 performs zero user mutations"
setup_mod_sandbox 1 30
printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
printf 'Asleep\n' > "$MOCK_STATE_DIR/wakefulness"

sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
cur_after=$(cat "$MOCK_STATE_DIR/current_user")
u10_after=$(cat "$MOCK_STATE_DIR/user_state_10")

if assert_eq "$cur_after" "10" "DRY_RUN=1 must not switch user" && \
   assert_eq "$u10_after" "RUNNING_UNLOCKED" "DRY_RUN=1 must not stop User 10" && \
   assert_file_not_contains "$MOCK_CALL_LOG" "switch-user" "DRY_RUN=1 must not call switch-user" && \
   assert_file_not_contains "$MOCK_CALL_LOG" "stop-user" "DRY_RUN=1 must not call stop-user" && \
   assert_file_contains "$MODDIR/auto_switch.log" "DRY-RUN" "DRY_RUN=1 must log DRY-RUN decisions"; then
  pass_test
fi
teardown_sandbox

# ── Test 3: Scenario B (background User 10 stopped) & idle fast-path ─
begin_test "auto_switch: Scenario B stops background User 10 & skips when idle"
# Part A: User 0 + OFF + User 10 running in background -> stops User 10
setup_mod_sandbox 0 30
printf '0\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_LOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
printf 'Asleep\n' > "$MOCK_STATE_DIR/wakefulness"

sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
u10_after=$(cat "$MOCK_STATE_DIR/user_state_10")
stopped_called=0
grep -q "stop-user" "$MOCK_CALL_LOG" && stopped_called=1
teardown_sandbox

# Part B: User 0 + OFF + User 10 already STOPPED -> idle fast path (no stop-user)
setup_mod_sandbox 0 30
printf '0\n' > "$MOCK_STATE_DIR/current_user"
printf 'STOPPED\n' > "$MOCK_STATE_DIR/user_state_10"
printf 'Asleep\n' > "$MOCK_STATE_DIR/wakefulness"

sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
idle_stop_called=0
grep -q "stop-user" "$MOCK_CALL_LOG" && idle_stop_called=1

if assert_eq "$u10_after" "STOPPED" "Scenario B must stop background User 10" && \
   assert_eq "$stopped_called" "1" "Scenario B must invoke stop-user for running secondary user" && \
   assert_eq "$idle_stop_called" "0" "Scenario B idle path must not invoke stop-user"; then
  pass_test
fi
teardown_sandbox

# ── Test 4: Display-state precedence fallback (power -> display -> backlight) ─
begin_test "auto_switch: display precedence fallback (display & actual_brightness)"
# Part A: dumpsys power empty -> falls back to dumpsys display=OFF
setup_mod_sandbox 0 30
export MOCK_DUMPSYS_POWER_EMPTY=1
printf 'OFF\n' > "$MOCK_STATE_DIR/screen_state"
printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
cur_disp=$(cat "$MOCK_STATE_DIR/current_user")
unset MOCK_DUMPSYS_POWER_EMPTY
teardown_sandbox

# Part B: dumpsys power & display empty -> falls back to actual_brightness=0 (OFF)
setup_mod_sandbox 0 30
export MOCK_DUMPSYS_POWER_EMPTY=1
export MOCK_DUMPSYS_DISPLAY_EMPTY=1
printf '0\n' > "$SYSFS_BACKLIGHT_DIR/actual_brightness"
printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
cur_bl_off=$(cat "$MOCK_STATE_DIR/current_user")
unset MOCK_DUMPSYS_POWER_EMPTY MOCK_DUMPSYS_DISPLAY_EMPTY
teardown_sandbox

# Part C: dumpsys power & display empty, actual_brightness=120 (ON) -> must NOT switch
setup_mod_sandbox 0 30
export MOCK_DUMPSYS_POWER_EMPTY=1
export MOCK_DUMPSYS_DISPLAY_EMPTY=1
printf '120\n' > "$SYSFS_BACKLIGHT_DIR/actual_brightness"
printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
cur_bl_on=$(cat "$MOCK_STATE_DIR/current_user")
unset MOCK_DUMPSYS_POWER_EMPTY MOCK_DUMPSYS_DISPLAY_EMPTY

if assert_eq "$cur_disp" "0" "dumpsys display=OFF fallback must trigger Scenario A" && \
   assert_eq "$cur_bl_off" "0" "actual_brightness=0 fallback must trigger Scenario A" && \
   assert_eq "$cur_bl_on" "10" "actual_brightness=120 (ON) must NOT trigger Scenario A"; then
  pass_test
fi
teardown_sandbox

# ── Test 5: ON cancels timer & 60Hz skips polling churn when OFF ─
begin_test "auto_switch: ON state cancels timer & skips 60Hz churn while OFF"
setup_mod_sandbox 0 30
# Part A: Start Asleep on User 10 (timer starts), wake to Awake on sleep call 1 (timer cancels)
printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
printf 'Asleep\n' > "$MOCK_STATE_DIR/wakefulness"
export MOCK_WAKE_ON_SLEEP_CALL=1
export AUTO_SWITCH_MAX_LOOPS=3
sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
cur_wake=$(cat "$MOCK_STATE_DIR/current_user")
unset MOCK_WAKE_ON_SLEEP_CALL
teardown_sandbox

# Part B: Stay Asleep on User 0 for 3 ticks (60s boottime) -> no 60Hz settings churn while Asleep
setup_mod_sandbox 0 30
printf '0\n' > "$MOCK_STATE_DIR/current_user"
printf 'Asleep\n' > "$MOCK_STATE_DIR/wakefulness"
export AUTO_SWITCH_MAX_LOOPS=3
sh "$MODDIR/auto_switch.sh" >/dev/null 2>&1
reapply_cnt=$(grep -c "settings --user 0 put system peak_refresh_rate" "$MOCK_CALL_LOG" || true)
reapply_cnt="${reapply_cnt:-0}"

if assert_eq "$cur_wake" "10" "ON wake must cancel timer and keep User 10 active" && \
   [ "$reapply_cnt" -le 2 ]; then
  pass_test
elif [ "$cur_wake" = "10" ]; then
  fail_test "60Hz settings churned $reapply_cnt times while display was Asleep"
fi
teardown_sandbox

report_results "test_auto_switch"
