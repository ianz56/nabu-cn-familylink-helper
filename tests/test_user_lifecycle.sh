#!/bin/sh
# Unit/mock tests for lib/user_lifecycle.sh.

TEST_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$TEST_DIR/mocks/test_helpers.sh"

LIB_COMMON="$REPO_ROOT/lib/common.sh"
LIB_USER="$REPO_ROOT/lib/user_lifecycle.sh"
if [ ! -f "$LIB_COMMON" ] || [ ! -f "$LIB_USER" ]; then
  printf 'FAIL: %s or %s not found\n' "$LIB_COMMON" "$LIB_USER" >&2
  exit 1
fi

setup_multi_users() {
  cat > "$MOCK_STATE_DIR/users_list_v" <<'EOF'
6 users:
  0: id=0, name=Ian Perdiansah, type=full.SYSTEM, flags=ADMIN|FULL|INITIALIZED|MAIN|PRIMARY|SYSTEM (running) (current) (visible)
  1: id=10, name=security space, type=full.SECONDARY, flags=ADMIN|FULL|INITIALIZED|PRIMARY (profile-owner)
  2: id=11, name=Work, type=profile.MANAGED, flags=MANAGED_PROFILE|INITIALIZED
  3: id=12, name=Guest, type=full.GUEST, flags=GUEST|FULL
  4: id=13, name=Private, type=profile.PRIVATE, flags=PRIVATE|PROFILE
  5: id=14, name=Clone, type=profile.CLONE, flags=CLONE|PROFILE
EOF
  printf 'STOPPED\n' > "$MOCK_STATE_DIR/user_state_10"
  printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_0"
}

# ── Test 1: Dynamic user discovery & eligibility matrix ───────────
begin_test "user_lifecycle: discovery & eligibility (User 0, profiles, guest, User 10)"
setup_sandbox
setup_multi_users
. "$LIB_COMMON"
. "$LIB_USER"

tmp_users="$RUN_DIR/discovered_users.txt"
discover_users "$tmp_users"
rc_disc=$?

ALLOW_STOP_GUEST=0
e0=0; is_eligible_secondary_user 0 "full.SYSTEM" && e0=1
e10=1; is_eligible_secondary_user 10 "full.SECONDARY" && e10=0
e11=0; is_eligible_secondary_user 11 "profile.MANAGED" && e11=1
e12_off=0; is_eligible_secondary_user 12 "full.GUEST" && e12_off=1
e13=0; is_eligible_secondary_user 13 "profile.PRIVATE" && e13=1
e14=0; is_eligible_secondary_user 14 "profile.CLONE" && e14=1
ebad=0; is_eligible_secondary_user "abc" "full.SECONDARY" && ebad=1

ALLOW_STOP_GUEST=1
e12_on=1; is_eligible_secondary_user 12 "full.GUEST" && e12_on=0
e12_restr=0; is_eligible_secondary_user 12 "full.GUEST" "GUEST|RESTRICTED" && e12_restr=1
e12_sys=0; is_eligible_secondary_user 12 "full.GUEST" "GUEST|SYSTEM" && e12_sys=1

if assert_eq "$rc_disc" "0" "discover_users should succeed" && \
   assert_file_contains "$tmp_users" "10|full.SECONDARY" "User 10 must be discovered" && \
   assert_eq "$e0" "0" "User 0 must be rejected" && \
   assert_eq "$e10" "0" "User 10 full.SECONDARY must be eligible" && \
   assert_eq "$e11" "0" "profile.MANAGED must be rejected" && \
   assert_eq "$e12_off" "0" "full.GUEST rejected when ALLOW_STOP_GUEST=0" && \
   assert_eq "$e12_on" "0" "full.GUEST accepted when ALLOW_STOP_GUEST=1" && \
   assert_eq "$e12_restr" "0" "ALLOW_STOP_GUEST=1 must still reject RESTRICTED uflags" && \
   assert_eq "$e12_sys" "0" "ALLOW_STOP_GUEST=1 must still reject SYSTEM uflags" && \
   assert_eq "$e13" "0" "profile.PRIVATE must be rejected" && \
   assert_eq "$e14" "0" "profile.CLONE must be rejected" && \
   assert_eq "$ebad" "0" "non-numeric UID must be rejected"; then
  pass_test
fi
teardown_sandbox

# ── Test 2: Lifecycle state detection ─────────────────────────────
begin_test "user_lifecycle: get_user_lifecycle_state across states"
setup_sandbox
setup_multi_users
. "$LIB_COMMON"
. "$LIB_USER"

printf 'STOPPED\n' > "$MOCK_STATE_DIR/user_state_10"
s_stopped=$(get_user_lifecycle_state 10)
printf 'RUNNING_LOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
s_locked=$(get_user_lifecycle_state 10)
printf 'STOPPING\n' > "$MOCK_STATE_DIR/user_state_10"
s_stopping=$(get_user_lifecycle_state 10)
printf 'UNKNOWN\n' > "$MOCK_STATE_DIR/user_state_10"
s_unknown=$(get_user_lifecycle_state 10)

if assert_eq "$s_stopped" "STOPPED" "should detect STOPPED" && \
   assert_eq "$s_locked" "RUNNING_LOCKED" "should detect RUNNING_LOCKED" && \
   assert_eq "$s_stopping" "STOPPING" "should detect STOPPING" && \
   assert_eq "$s_unknown" "UNKNOWN" "should detect UNKNOWN"; then
  pass_test
fi
teardown_sandbox

# ── Test 3: Protection against stopping User 0 or foreground user ─
begin_test "user_lifecycle: refuses User 0 and foreground user"
setup_sandbox
setup_multi_users
. "$LIB_COMMON"
. "$LIB_USER"

printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"

stop_eligible_user 0 5
rc_u0=$?
stop_eligible_user 10 5
rc_fg=$?

if assert_ne "$rc_u0" "0" "stopping User 0 must fail" && \
   assert_ne "$rc_fg" "0" "stopping active foreground user 10 must fail" && \
   assert_file_not_contains "$MOCK_CALL_LOG" "stop-user" "must never invoke stop-user for 0 or fg user"; then
  pass_test
fi
teardown_sandbox

# ── Test 4: STOPPED no-op, STOPPING wait without duplicate stop, UNKNOWN abort ─
begin_test "user_lifecycle: STOPPED/STOPPING/UNKNOWN state branches"
setup_sandbox
setup_multi_users
. "$LIB_COMMON"
. "$LIB_USER"

# Already STOPPED -> return 0, no stop-user call
printf 'STOPPED\n' > "$MOCK_STATE_DIR/user_state_10"
stop_eligible_user 10 5
rc_already=$?

# STOPPING -> transitions after 1 poll without calling stop-user
: > "$MOCK_CALL_LOG"
printf 'STOPPING\n' > "$MOCK_STATE_DIR/user_state_10"
printf '1\n' > "$MOCK_STATE_DIR/user_stopped_countdown_10"
stop_eligible_user 10 5
rc_stopping=$?
dup_stop_logged=0
grep -q "stop-user" "$MOCK_CALL_LOG" && dup_stop_logged=1

# UNKNOWN -> re-probes once and returns 2
printf 'UNKNOWN\n' > "$MOCK_STATE_DIR/user_state_10"
stop_eligible_user 10 5
rc_unk=$?

if assert_eq "$rc_already" "0" "STOPPED user should return 0" && \
   assert_eq "$rc_stopping" "0" "STOPPING user should poll to STOPPED and return 0" && \
   assert_eq "$dup_stop_logged" "0" "STOPPING state must not issue duplicate stop-user" && \
   assert_eq "$rc_unk" "2" "UNKNOWN state must safely abort with return 2"; then
  pass_test
fi
teardown_sandbox

# ── Test 5: DRY_RUN=1 no-op vs Live stop & STOPPED verification ───
begin_test "user_lifecycle: DRY_RUN=1 no-op and live STOPPED verification"
setup_sandbox
setup_multi_users
. "$LIB_COMMON"
. "$LIB_USER"
STOP_USER_TIMEOUT=5
STOP_VERIFY_TIMEOUT=3

# DRY_RUN=1 with assumed_fg_user=0 while User 10 is still foreground in mock
printf '10\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_UNLOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
DRY_RUN=1
stop_eligible_user 10 5 0
rc_dry=$?
dry_called_stop=0
grep -q "stop-user" "$MOCK_CALL_LOG" && dry_called_stop=1

# Live stop where stop-user returns 0 ONLY AFTER verification fails if stuck in RUNNING_LOCKED
DRY_RUN=0
: > "$MOCK_CALL_LOG"
printf '0\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_LOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
printf 'RUNNING_LOCKED\n' > "$MOCK_STATE_DIR/stop_user_leaves_state_10"
stop_eligible_user 10 3
rc_unverified=$?

# Live stop where stop-user succeeds and transitions to STOPPED
rm -f "$MOCK_STATE_DIR/stop_user_leaves_state_10"
printf 'RUNNING_LOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
stop_eligible_user 10 5
rc_live=$?

# Per-user lock contention: hold flock when available, else active PID in lockfile
: > "$MOCK_CALL_LOG"
printf 'RUNNING_LOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
if command -v flock >/dev/null 2>&1; then
  ( flock 8; /bin/sleep 5 ) 8>"$RUN_DIR/nabu_stop_user_10.lock" &
  holder_pid=$!
  /bin/sleep 1
else
  /bin/sleep 5 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$RUN_DIR/nabu_stop_user_10.lock"
fi
stop_eligible_user 10 5
rc_locked=$?
kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
rm -f "$RUN_DIR/nabu_stop_user_10.lock"
locked_called_stop=0
grep -q "stop-user" "$MOCK_CALL_LOG" && locked_called_stop=1

if assert_eq "$rc_dry" "0" "DRY_RUN=1 stop should return 0" && \
   assert_eq "$dry_called_stop" "0" "DRY_RUN=1 must not execute stop-user" && \
   assert_file_contains "$LOGFILE" "DRY-RUN" "DRY_RUN=1 must log DRY-RUN" && \
   assert_ne "$rc_unverified" "0" "stop-user returning 0 while still RUNNING_LOCKED must fail verification" && \
   assert_eq "$rc_live" "0" "live stop verified STOPPED must return 0" && \
   assert_ne "$rc_locked" "0" "active per-user lock must block concurrent stop" && \
   assert_eq "$locked_called_stop" "0" "busy per-user lock must not invoke stop-user"; then
  pass_test
fi
teardown_sandbox

report_results "test_user_lifecycle"
