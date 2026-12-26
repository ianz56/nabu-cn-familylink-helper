#!/bin/sh
# Unit/mock tests for lib/cpu_thermal.sh.

TEST_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$TEST_DIR/mocks/test_helpers.sh"
. "$TEST_DIR/mocks/sysfs_fixtures.sh"

LIB_COMMON="$REPO_ROOT/lib/common.sh"
LIB_CPU="$REPO_ROOT/lib/cpu_thermal.sh"
if [ ! -f "$LIB_COMMON" ] || [ ! -f "$LIB_CPU" ]; then
  printf 'FAIL: %s or %s not found\n' "$LIB_COMMON" "$LIB_CPU" >&2
  exit 1
fi

# ── Test 1: Dynamic non-standard policy discovery & cluster ranking ─
begin_test "cpu_thermal: non-standard policy IDs (2, 5, 8) & cluster mapping"
setup_sandbox
setup_cpu_policies_nonstandard
setup_thermal_zones_fixture
setup_gpu_fixture
. "$LIB_COMMON"
. "$LIB_CPU"
discover_cpu_policies
rc=$?
classify_cpu_policies
if assert_eq "$rc" "0" "discover_cpu_policies should succeed" && \
   assert_eq "$(get_policy_var 2 CLUSTER)" "little" "policy2 should be little" && \
   assert_eq "$(get_policy_var 5 CLUSTER)" "big" "policy5 should be big" && \
   assert_eq "$(get_policy_var 8 CLUSTER)" "prime" "policy8 should be prime"; then
  pass_test
fi
teardown_sandbox

# ── Test 2: Partial uninspectable policy vs all-uninspectable fail-closed ─
begin_test "cpu_thermal: partial uninspectable isolation & fail-closed on zero valid"
setup_sandbox
setup_cpu_policies_nonstandard
. "$LIB_COMMON"
. "$LIB_CPU"
rm -f "$SYSFS_CPU_ROOT/policy5/cpuinfo_max_freq"
discover_cpu_policies
rc_partial=$?
st2=$(get_policy_var 2 STATUS)
st5=$(get_policy_var 5 STATUS)

rm -f "$SYSFS_CPU_ROOT/policy2/cpuinfo_max_freq" "$SYSFS_CPU_ROOT/policy8/cpuinfo_max_freq"
discover_cpu_policies
rc_all=$?
if assert_eq "$rc_partial" "0" "partial uninspectable should still return 0" && \
   assert_eq "$st2" "VALID" "policy2 must be VALID" && \
   assert_eq "$st5" "UNINSPECTABLE" "broken policy5 must be UNINSPECTABLE" && \
   assert_eq "$rc_all" "1" "zero valid policies must fail closed (return 1)" && \
   assert_file_contains "$LOGFILE" "ERROR" "uninspectable policy must log ERROR"; then
  pass_test
fi
teardown_sandbox

# ── Test 3: select_valid_freq snapping & floor/ceiling clamping ───
begin_test "cpu_thermal: select_valid_freq snaps down & respects scaling_min_freq"
setup_sandbox
setup_cpu_policies_nonstandard
. "$LIB_COMMON"
. "$LIB_CPU"
avail2="300000 576000 844800 1113600 1382400 1478400 1555200 1632000 1708800 1785600"
f1=$(select_valid_freq 1500000 844800 1785600 "$avail2")
f2=$(select_valid_freq 500000 844800 1785600 "$avail2")
f3=$(select_valid_freq 2000000 844800 1632000 "$avail2")
if assert_eq "$f1" "1478400" "1500000 should snap down to 1478400" && \
   assert_eq "$f2" "844800" "target below scaling_min_freq must clamp to 844800" && \
   assert_eq "$f3" "1632000" "target above max_cap must clamp to 1632000"; then
  pass_test
fi
teardown_sandbox

# ── Test 4: Boot-throttled warning, pre_cap sampling, ceiling-only & safe restore ─
begin_test "cpu_thermal: ceiling-only rule (never raises vendor cap) & safe restore"
setup_sandbox
setup_cpu_policies_nonstandard
setup_thermal_zones_fixture
setup_gpu_fixture
# Simulate boot-throttled policy2 (1382400 < hw_max 1785600) AND vendor cap below Tier 2 (1632000)
printf '1382400\n' > "$SYSFS_CPU_ROOT/policy2/scaling_max_freq"
. "$LIB_COMMON"
. "$LIB_CPU"
capture_baseline_frequencies
find_thermal_sensor

# Trigger Tier 2 (>=38000 mC)
printf '38500\n' > "$SYSFS_THERMAL_ROOT/thermal_zone12/temp"
apply_thermal_tier

p2_after_cap=$(cat "$SYSFS_CPU_ROOT/policy2/scaling_max_freq")
p5_after_cap=$(cat "$SYSFS_CPU_ROOT/policy5/scaling_max_freq")

# Simulate vendor lowering policy5 even further (1401600 < 1920000) before restore
printf '1401600\n' > "$SYSFS_CPU_ROOT/policy5/scaling_max_freq"
restore_baseline_frequencies

p5_after_restore=$(cat "$SYSFS_CPU_ROOT/policy5/scaling_max_freq")
p8_after_restore=$(cat "$SYSFS_CPU_ROOT/policy8/scaling_max_freq")

if assert_file_contains "$LOGFILE" "WARN" "boot-throttled policy2 should log WARN" && \
   assert_eq "$p2_after_cap" "1382400" "daemon must not raise policy2 above vendor cap 1382400" && \
   assert_eq "$p5_after_cap" "1920000" "policy5 should be capped to Tier 2 1920000" && \
   assert_eq "$p5_after_restore" "1401600" "restore must not raise policy5 lowered further by vendor" && \
   assert_eq "$p8_after_restore" "2956800" "policy8 matching LAST_CAP must restore to pre_cap 2956800"; then
  pass_test
fi
teardown_sandbox

# ── Test 5: Missing GPU graceful skip & devfreq/max_freq ceiling ──
begin_test "cpu_thermal: missing kgsl-3d0 skip & devfreq/max_freq ceiling respect"
setup_sandbox
setup_cpu_policies_nonstandard
setup_thermal_zones_fixture
rm -rf "$SYSFS_GPU_DIR"
. "$LIB_COMMON"
. "$LIB_CPU"
capture_baseline_frequencies
find_thermal_sensor
printf '38500\n' > "$SYSFS_THERMAL_ROOT/thermal_zone12/temp"
apply_thermal_tier
rc_nogpu=$?
p5_nogpu=$(cat "$SYSFS_CPU_ROOT/policy5/scaling_max_freq")
restore_baseline_frequencies

# Re-init with GPU + devfreq/max_freq=499200000 -> Tier 1 (585000000) must clamp to 499200000
setup_gpu_fixture
printf '499200000\n' > "$SYSFS_GPU_DIR/devfreq/max_freq"
capture_baseline_frequencies
printf '36500\n' > "$SYSFS_THERMAL_ROOT/thermal_zone12/temp"
apply_thermal_tier
gpu_tier1=$(cat "$SYSFS_GPU_DIR/max_gpuclk")

if assert_eq "$rc_nogpu" "0" "missing GPU should not fail thermal apply" && \
   assert_eq "$p5_nogpu" "1920000" "CPU capping must still work when GPU missing" && \
   assert_eq "$gpu_tier1" "499200000" "GPU cap must respect devfreq/max_freq=499200000"; then
  pass_test
fi
teardown_sandbox

# ── Test 6: Thermal sensor priority, sentinel rejection, C->mC & hysteresis ─
begin_test "cpu_thermal: sensor fallback, sentinel rejection, C->mC & hysteresis"
setup_sandbox
setup_cpu_policies_nonstandard
setup_thermal_zones_fixture
. "$LIB_COMMON"
. "$LIB_CPU"
find_thermal_sensor
tz1="$THERMAL_ZONE_TYPE"
rm -rf "$SYSFS_THERMAL_ROOT/thermal_zone12"
find_thermal_sensor
tz2="$THERMAL_ZONE_TYPE"
printf '38\n' > "$SYSFS_THERMAL_ROOT/thermal_zone7/temp"
mc=$(read_thermal_mc)

t_up=$(compute_thermal_tier 36000 0)
t_hold=$(compute_thermal_tier 35500 1)
t_rec=$(compute_thermal_tier 34999 1)
t4_hold=$(compute_thermal_tier 41500 4)
t4_rec=$(compute_thermal_tier 40999 4)

if assert_eq "$tz1" "quiet_therm" "first choice must be quiet_therm" && \
   assert_eq "$tz2" "cpu_therm" "fallback should pick cpu_therm over disabled/sentinel zones" && \
   assert_eq "$mc" "38000" "Celsius 38 should normalize to 38000 mC" && \
   assert_eq "$t_up" "1" "36000 mC should enter Tier 1" && \
   assert_eq "$t_hold" "1" "35500 mC should hold Tier 1 (hysteresis)" && \
   assert_eq "$t_rec" "0" "34999 mC should recover to Tier 0" && \
   assert_eq "$t4_hold" "4" "41500 mC should hold Tier 4" && \
   assert_eq "$t4_rec" "3" "40999 mC should recover Tier 4 -> 3"; then
  pass_test
fi
teardown_sandbox

# ── Test 7: EXIT/TERM trap restores baseline frequencies ──────────
begin_test "cpu_thermal: EXIT/TERM signal trap restores frequencies"
setup_sandbox
setup_cpu_policies_nonstandard
setup_thermal_zones_fixture
setup_gpu_fixture
sh -c '
  . "$1"
  . "$2"
  capture_baseline_frequencies
  find_thermal_sensor
  trap "restore_baseline_frequencies" EXIT INT TERM
  printf "42500\n" > "$SYSFS_THERMAL_ROOT/thermal_zone12/temp"
  apply_thermal_tier
  exit 0
' _ "$LIB_COMMON" "$LIB_CPU"
p8_after_exit=$(cat "$SYSFS_CPU_ROOT/policy8/scaling_max_freq")
if assert_eq "$p8_after_exit" "2956800" "EXIT trap must restore policy8 to 2956800"; then
  pass_test
fi
teardown_sandbox

# ── Test 8: Readback conflict emits rate-limited WARN ─────────────
begin_test "cpu_thermal: readback conflict emits rate-limited WARN"
setup_sandbox
setup_cpu_policies_nonstandard
. "$LIB_COMMON"
. "$LIB_CPU"
capture_baseline_frequencies
# Make policy2/scaling_max_freq read-only so write fails and readback > eff_target
chmod 444 "$SYSFS_CPU_ROOT/policy2/scaling_max_freq"
r_warn=0
apply_policy_cap 2 1478400 || r_warn=$?
apply_policy_cap 2 1478400 || true
chmod 644 "$SYSFS_CPU_ROOT/policy2/scaling_max_freq" 2>/dev/null || true
warn_cnt=$(grep -c "cap write/readback conflict" "$LOGFILE" 2>/dev/null || true)
warn_cnt="${warn_cnt:-0}"
if assert_ne "$r_warn" "0" "readback mismatch should return non-zero" && \
   assert_eq "$warn_cnt" "1" "conflict WARN should be rate-limited to once per 60s"; then
  pass_test
fi
teardown_sandbox

# ── Test 9: Stale-boot BASELINE_FILE ignored on cold restore_baseline_frequencies ─
begin_test "cpu_thermal: stale-boot BASELINE_FILE ignored on cold restore"
setup_sandbox
setup_cpu_policies_nonstandard
. "$LIB_COMMON"
. "$LIB_CPU"
# Write a stale BASELINE_FILE from a previous boot with a low throttled PRE_CAP
cat > "$BASELINE_FILE" <<'EOF'
BASELINE_BOOT_ID="stale-prior-boot-9999"
CPU_POLICIES="2 5 8"
CPU_VALID_POLICIES="2 5 8"
CPU_HW_MAX_2="1785600"
CPU_BOOT_MAX_2="1113600"
CPU_PRE_CAP_2="1113600"
CPU_LAST_CAP_2="1478400"
EOF
# Simulate current boot having policy2 capped at 1478400 without in-memory state
printf '1478400\n' > "$SYSFS_CPU_ROOT/policy2/scaling_max_freq"
restore_baseline_frequencies
p2_cold=$(cat "$SYSFS_CPU_ROOT/policy2/scaling_max_freq")
# Stale BASELINE_FILE must NOT cause restore to write stale 1113600 or clear/touch 1478400 using stale state
if assert_eq "$p2_cold" "1478400" "cold restore must ignore stale-boot BASELINE_FILE and not apply stale 1113600"; then
  pass_test
fi
teardown_sandbox

# ── Test 10: Tier 3 targets align with mi_thermald SM8150 SS steps ─
begin_test "cpu_thermal: Tier 3 big/prime targets align with mi_thermald"
setup_sandbox
setup_cpu_policies_nonstandard
. "$LIB_COMMON"
. "$LIB_CPU"
capture_baseline_frequencies
t3_big=$(_tier_target_for_policy 3 big 2419200 2419200 "710400 1401600 1612800 1708800 1804800 1920000 2419200")
t3_prime=$(_tier_target_for_policy 3 prime 2956800 2956800 "825600 1401600 1612800 1708800 1920000 2956800")
if assert_eq "$t3_big" "1804800" "Tier 3 big must match mi_thermald [SS-CPU4] 1804800" && \
   assert_eq "$t3_prime" "1708800" "Tier 3 prime must match mi_thermald [SS-CPU7] 1708800"; then
  pass_test
fi
teardown_sandbox

# ── Test 11: Per-policy conflict backoff yields then clears on target change ─
begin_test "cpu_thermal: conflict backoff suppresses retries then clears on new target"
setup_sandbox
setup_cpu_policies_nonstandard
. "$LIB_COMMON"
. "$LIB_CPU"
capture_baseline_frequencies
printf '100.00 0.00\n' > "$PROC_UPTIME"
chmod 444 "$SYSFS_CPU_ROOT/policy5/scaling_max_freq"
r_first=0
apply_policy_cap 5 1804800 || r_first=$?
r_backoff=0
apply_policy_cap 5 1804800 || r_backoff=$?
bt=$(get_policy_var 5 BACKOFF_TARGET)
bu=$(get_policy_var 5 BACKOFF_UNTIL)
# Change target to Tier 4 (1401600) while still inside backoff window; make writable again
chmod 644 "$SYSFS_CPU_ROOT/policy5/scaling_max_freq" 2>/dev/null || true
r_new=0
apply_policy_cap 5 1401600 || r_new=$?
p5_new=$(cat "$SYSFS_CPU_ROOT/policy5/scaling_max_freq")
bt_after=$(get_policy_var 5 BACKOFF_TARGET)
if assert_ne "$r_first" "0" "first conflict must return non-zero" && \
   assert_eq "$r_backoff" "0" "second call inside backoff window must yield cleanly" && \
   assert_eq "$bt" "1804800" "backoff target must record conflicting frequency" && \
   assert_eq "$bu" "130" "backoff_until must be now + 30s" && \
   assert_eq "$r_new" "0" "new target must bypass backoff immediately" && \
   assert_eq "$p5_new" "1401600" "new target must be applied to sysfs" && \
   assert_eq "$bt_after" "" "backoff target must clear after successful write"; then
  pass_test
fi
teardown_sandbox

report_results "test_cpu_thermal"
