#!/bin/sh
# Gate 2 deterministic regression tests for discovered v2.3.0 edge-case bugs.

TEST_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$TEST_DIR/mocks/test_helpers.sh"
. "$TEST_DIR/mocks/sysfs_fixtures.sh"

LIB_COMMON="$REPO_ROOT/lib/common.sh"
LIB_CPU="$REPO_ROOT/lib/cpu_thermal.sh"
LIB_USER="$REPO_ROOT/lib/user_lifecycle.sh"
POST_FS="$REPO_ROOT/post-fs-data.sh"

# ── Regression 1: Leading-zero thermal readings (octal hazard) ────
begin_test "reg1: cpu_thermal read_thermal_mc handles leading zeros (08, 09, 0039)"
setup_sandbox
setup_thermal_zones_fixture
. "$LIB_COMMON"
. "$LIB_CPU"
tz="$SYSFS_THERMAL_ROOT/thermal_zone99"
mkdir -p "$tz"
printf 'custom_therm\n' > "$tz/type"
printf 'enabled\n' > "$tz/mode"

printf '08\n' > "$tz/temp"
v08=$(read_thermal_mc "$tz" 2>/dev/null || echo "ERR")
printf '09\n' > "$tz/temp"
v09=$(read_thermal_mc "$tz" 2>/dev/null || echo "ERR")
printf '0039\n' > "$tz/temp"
v39=$(read_thermal_mc "$tz" 2>/dev/null || echo "ERR")

if assert_eq "$v08" "8000" "08 C must normalize to 8000 mC without octal error" && \
   assert_eq "$v09" "9000" "09 C must normalize to 9000 mC without octal error" && \
   assert_eq "$v39" "39000" "0039 C must normalize to 39000 mC without octal error"; then
  pass_test
fi
teardown_sandbox

# ── Regression 2: pm list users fallback respects FLAG_PROFILE (0x1000) ─
begin_test "reg2: user_lifecycle pm fallback excludes FLAG_PROFILE (0x1000) Private/Clone"
setup_sandbox
. "$LIB_COMMON"
. "$LIB_USER"
export MOCK_CMD_USER_FAIL=1
cat > "$MOCK_STATE_DIR/pm_list_users" <<'EOF'
Users:
	UserInfo{0:Owner:4c13} running
	UserInfo{10:security space:40000412} running
	UserInfo{13:Private:1010} running
	UserInfo{14:Clone:1010} running
EOF
tmp_pm="$RUN_DIR/pm_reg.txt"
discover_users "$tmp_pm"
ALLOW_STOP_GUEST=0
e10=0; e13=0; e14=0
while IFS='|' read -r uid ut uf st mk; do
  if is_eligible_secondary_user "$uid" "$ut" "$uf"; then
    case "$uid" in
      10) e10=1 ;;
      13) e13=1 ;;
      14) e14=1 ;;
    esac
  fi
done < "$tmp_pm"
unset MOCK_CMD_USER_FAIL

if assert_eq "$e10" "1" "User 10 secondary must be eligible" && \
   assert_eq "$e13" "0" "User 13 Private (FLAG_PROFILE 0x1000) must NOT be eligible" && \
   assert_eq "$e14" "0" "User 14 Clone (FLAG_PROFILE 0x1000) must NOT be eligible"; then
  pass_test
fi
teardown_sandbox

# ── Regression 3: post-fs-data.sh multi-line XML & single-quoted attrs ─
begin_test "reg3: post-fs-data patches multi-line XML and single-quoted attributes"
setup_sandbox
MODDIR="$TEST_SANDBOX/mod"
mkdir -p "$MODDIR"
cp "$POST_FS" "$MODDIR/post-fs-data.sh"
cp -r "$REPO_ROOT/lib" "$MODDIR/"
export SYSTEM_USERS_DIR="$TEST_SANDBOX/data/system/users"
export TMP_DIR="$RUN_DIR"
export ABX2XML_BIN="$(command -v abx2xml)"
export XML2ABX_BIN="$(command -v xml2abx)"
mkdir -p "$SYSTEM_USERS_DIR/10" "$SYSTEM_USERS_DIR/11"

cat > "$SYSTEM_USERS_DIR/10/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner
  package="com.google.android.gms.supervision"
  component="com.google.android.gms.supervision/Receiver" />
EOF

cat > "$SYSTEM_USERS_DIR/11/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner package='com.google.android.gms.supervision' isPoOrganizationOwnedDevice='false' />
EOF

sh "$MODDIR/post-fs-data.sh"
if assert_file_contains "$SYSTEM_USERS_DIR/10/profile_owner.xml" 'isPoOrganizationOwnedDevice="true"' "multi-line XML must be patched" && \
   assert_file_contains "$SYSTEM_USERS_DIR/11/profile_owner.xml" 'isPoOrganizationOwnedDevice=' "single-quoted attr must be patched" && \
   assert_file_not_contains "$SYSTEM_USERS_DIR/11/profile_owner.xml" "isPoOrganizationOwnedDevice='false'" "single-quoted false must be replaced"; then
  pass_test
fi
teardown_sandbox

# ── Regression 4: Concurrent stale-lock recovery without double-acquire ─
begin_test "reg4: common acquire_singleton_lock concurrent stale recovery allows max 1 winner"
setup_sandbox
. "$LIB_COMMON"
lockf="$RUN_DIR/reg4.lock"
pidf="$RUN_DIR/reg4.pid"
double_wins=0
i=0
while [ "$i" -lt 6 ]; do
  printf '999999\n' > "$lockf"
  printf '999999\n' > "$pidf"
  sh -c '. "$1"; acquire_singleton_lock "$2" "$3" "sh" || exit 1; /bin/sleep 1; release_singleton_lock; exit 0' _ "$LIB_COMMON" "$lockf" "$pidf" &
  p1=$!
  sh -c '. "$1"; acquire_singleton_lock "$2" "$3" "sh" || exit 1; /bin/sleep 1; release_singleton_lock; exit 0' _ "$LIB_COMMON" "$lockf" "$pidf" &
  p2=$!
  wait "$p1"; r1=$?
  wait "$p2"; r2=$?
  w=0
  [ "$r1" -eq 0 ] && w=$((w + 1))
  [ "$r2" -eq 0 ] && w=$((w + 1))
  [ "$w" -ne 1 ] && double_wins=$((double_wins + 1))
  rm -f "$lockf" "$pidf"
  i=$((i + 1))
done
if assert_eq "$double_wins" "0" "stale lock recovery must never grant lock to two processes ($double_wins/6 double wins)"; then
  pass_test
fi
teardown_sandbox

# ── Regression 5: load_config blocks injection & rejects huge integers ─
begin_test "reg5: common load_config blocks command injection and rejects >=2^63 integers"
setup_sandbox
. "$LIB_COMMON"
pwn="$TEST_SANDBOX/pwned"
cat > "$TEST_SANDBOX/bad.conf" <<EOF
TIMEOUT=\$(touch "$pwn")
HEARTBEAT_INTERVAL=9223372036854775808
REFRESH_REAPPLY_INTERVAL=99999999999999999999999999
EOF
load_config "$TEST_SANDBOX/bad.conf" 2>/dev/null
if [ -f "$pwn" ]; then
  fail_test "config.conf command substitution was executed"
elif assert_eq "$HEARTBEAT_INTERVAL" "600" "2^63 overflow must revert to default 600" && \
     assert_eq "$REFRESH_REAPPLY_INTERVAL" "30" "huge integer must revert to default 30"; then
  pass_test
fi
teardown_sandbox

# ── Regression 6: mksh FD_CLOEXEC flock EBADF falls back to set -C lock ─
begin_test "reg6: common & user_lifecycle fall back cleanly on mksh flock EBADF"
setup_sandbox
mkdir -p "$TEST_SANDBOX/ebadf_bin"
cat > "$TEST_SANDBOX/ebadf_bin/flock" <<'EOF'
#!/bin/sh
printf 'flock: Bad file descriptor\n' >&2
exit 1
EOF
chmod +x "$TEST_SANDBOX/ebadf_bin/flock"
PATH="$TEST_SANDBOX/ebadf_bin:$PATH"
export PATH

. "$LIB_COMMON"
. "$LIB_USER"

lockf="$RUN_DIR/reg6_daemon.lock"
pidf="$RUN_DIR/reg6_daemon.pid"
acquire_singleton_lock "$lockf" "$pidf" "sh"
rc_acq=$?
sh -c '. "$1"; acquire_singleton_lock "$2" "$3" "sh" && exit 42 || exit 1' _ "$LIB_COMMON" "$lockf" "$pidf"
rc_dup=$?
release_singleton_lock

cat > "$MOCK_STATE_DIR/users_list_v" <<'EOF'
2 users:
  0: id=0, name=Primary, type=full.SYSTEM, flags=ADMIN|FULL|INITIALIZED|MAIN|PRIMARY|SYSTEM (running) (current) (visible)
  1: id=10, name=Second, type=full.SECONDARY, flags=ADMIN|FULL|INITIALIZED|PRIMARY (profile-owner)
EOF
printf '0\n' > "$MOCK_STATE_DIR/current_user"
printf 'RUNNING_LOCKED\n' > "$MOCK_STATE_DIR/user_state_10"
stop_eligible_user 10 5
rc_stop=$?

if assert_eq "$rc_acq" "0" "acquire_singleton_lock must fall back when flock gives EBADF" && \
   assert_ne "$rc_dup" "42" "second instance must still be rejected in fallback mode" && \
   assert_eq "$rc_stop" "0" "stop_eligible_user must fall back and stop User 10 on flock EBADF"; then
  pass_test
fi
teardown_sandbox

# ── Regression 7: >150KB dumpsys power avoids printf ARG_MAX in get_display_state ─
begin_test "reg7: auto_switch get_display_state handles >150KB dumpsys power without ARG_MAX"
setup_sandbox
MODDIR="$TEST_SANDBOX/mod"
mkdir -p "$MODDIR/lib"
cp "$REPO_ROOT/auto_switch.sh" "$MODDIR/auto_switch.sh"
cp "$REPO_ROOT/config.conf" "$MODDIR/config.conf"
cp "$REPO_ROOT/lib/"*.sh "$MODDIR/lib/"
export MOCK_DUMPSYS_LARGE_POWER=1
printf 'Asleep\n' > "$MOCK_STATE_DIR/wakefulness"
err_file="$TEST_SANDBOX/disp_err.log"
state=$(NABU_SOURCE_ONLY=1 sh -c '. "$1"; get_display_state' _ "$MODDIR/auto_switch.sh" 2>"$err_file")
unset MOCK_DUMPSYS_LARGE_POWER

if assert_eq "$state" "OFF" "get_display_state must parse Asleep -> OFF from >150KB dumpsys power" && \
   assert_file_not_contains "$err_file" "Argument list too long" "must not hit ARG_MAX on printf"; then
  pass_test
fi
teardown_sandbox

# ── Regression 8: service.sh ignores mksh flock EBADF on stale lockfile ─
begin_test "reg8: service.sh launches daemon when stale lockfile exists and flock fails with EBADF"
setup_sandbox
MODDIR="$TEST_SANDBOX/mod"
mkdir -p "$MODDIR/lib" "$TEST_SANDBOX/ebadf_bin"
cp "$REPO_ROOT/service.sh" "$REPO_ROOT/config.conf" "$MODDIR/"
cp "$REPO_ROOT/lib/"*.sh "$MODDIR/lib/"
printf '#!/bin/sh\nexit 0\n' > "$MODDIR/auto_switch.sh"
printf 'id=nabu-global-helper\nversion=v2.3.0\n' > "$MODDIR/module.prop"
cat > "$TEST_SANDBOX/ebadf_bin/flock" <<'EOF'
#!/bin/sh
printf 'flock: Bad file descriptor\n' >&2
exit 1
EOF
chmod +x "$TEST_SANDBOX/ebadf_bin/flock"
PATH="$TEST_SANDBOX/ebadf_bin:$PATH"
export PATH
sed 's/^BOOT_SETTLE_SECS=.*/BOOT_SETTLE_SECS=0/' "$MODDIR/config.conf" > "$MODDIR/config.conf.tmp"
mv "$MODDIR/config.conf.tmp" "$MODDIR/config.conf"
printf '999999\n' > "$RUN_DIR/nabu_auto_switch.lock"
printf '999999\n' > "$RUN_DIR/nabu_auto_switch.pid"
sh "$MODDIR/service.sh"
if assert_file_contains "$LOG_FILE" "auto_switch.sh daemon launched" "service.sh must launch auto_switch.sh despite stale lockfile + flock EBADF"; then
  pass_test
fi
teardown_sandbox

report_results "test_gate2_regressions"
