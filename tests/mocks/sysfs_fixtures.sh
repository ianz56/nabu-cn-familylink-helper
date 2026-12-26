#!/bin/sh
# Sysfs and /proc fixture builders for Lite-Nabu tests.

setup_cpu_policies_nonstandard() {
  # Non-standard policy IDs: policy2 (little), policy5 (big), policy8 (prime)
  rm -rf "$SYSFS_CPU_ROOT"/policy*
  mkdir -p "$SYSFS_CPU_ROOT/policy2" "$SYSFS_CPU_ROOT/policy5" "$SYSFS_CPU_ROOT/policy8"

  # policy2: little cluster (300000..1785600)
  printf '300000\n' > "$SYSFS_CPU_ROOT/policy2/cpuinfo_min_freq"
  printf '1785600\n' > "$SYSFS_CPU_ROOT/policy2/cpuinfo_max_freq"
  printf '300000\n' > "$SYSFS_CPU_ROOT/policy2/scaling_min_freq"
  printf '1785600\n' > "$SYSFS_CPU_ROOT/policy2/scaling_max_freq"
  printf '300000 576000 844800 1113600 1382400 1478400 1555200 1632000 1708800 1785600\n' \
    > "$SYSFS_CPU_ROOT/policy2/scaling_available_frequencies"

  # policy5: big cluster (710400..2419200)
  printf '710400\n' > "$SYSFS_CPU_ROOT/policy5/cpuinfo_min_freq"
  printf '2419200\n' > "$SYSFS_CPU_ROOT/policy5/cpuinfo_max_freq"
  printf '710400\n' > "$SYSFS_CPU_ROOT/policy5/scaling_min_freq"
  printf '2419200\n' > "$SYSFS_CPU_ROOT/policy5/scaling_max_freq"
  printf '710400 940800 1171200 1401600 1612800 1804800 1920000 2016000 2131200 2227200 2419200\n' \
    > "$SYSFS_CPU_ROOT/policy5/scaling_available_frequencies"

  # policy8: prime cluster (825600..2956800)
  printf '825600\n' > "$SYSFS_CPU_ROOT/policy8/cpuinfo_min_freq"
  printf '2956800\n' > "$SYSFS_CPU_ROOT/policy8/cpuinfo_max_freq"
  printf '825600\n' > "$SYSFS_CPU_ROOT/policy8/scaling_min_freq"
  printf '2956800\n' > "$SYSFS_CPU_ROOT/policy8/scaling_max_freq"
  printf '825600 1056000 1286400 1401600 1612800 1920000 2131200 2419200 2745600 2956800\n' \
    > "$SYSFS_CPU_ROOT/policy8/scaling_available_frequencies"
}

setup_gpu_fixture() {
  mkdir -p "$SYSFS_GPU_DIR/devfreq"
  printf '675000000\n' > "$SYSFS_GPU_DIR/max_gpuclk"
  printf '675000000 585000000 499200000 427000000 345000000 257000000\n' \
    > "$SYSFS_GPU_DIR/gpu_available_frequencies"
  printf '585000000\n' > "$SYSFS_GPU_DIR/devfreq/max_freq"
  printf '1\n' > "$SYSFS_GPU_DIR/max_pwrlevel"
}

setup_thermal_zones_fixture() {
  rm -rf "$SYSFS_THERMAL_ROOT"/thermal_zone*
  # Invalid/disabled/sentinel zones with lower numbers
  mkdir -p "$SYSFS_THERMAL_ROOT/thermal_zone1" "$SYSFS_THERMAL_ROOT/thermal_zone2" \
    "$SYSFS_THERMAL_ROOT/thermal_zone3" "$SYSFS_THERMAL_ROOT/thermal_zone7" \
    "$SYSFS_THERMAL_ROOT/thermal_zone12"

  printf 'pm8150b-wp-therm\n' > "$SYSFS_THERMAL_ROOT/thermal_zone1/type"
  printf 'disabled\n' > "$SYSFS_THERMAL_ROOT/thermal_zone1/mode"
  printf '\n' > "$SYSFS_THERMAL_ROOT/thermal_zone1/temp"

  printf 'sentinel-zone\n' > "$SYSFS_THERMAL_ROOT/thermal_zone2/type"
  printf 'enabled\n' > "$SYSFS_THERMAL_ROOT/thermal_zone2/mode"
  printf -- '-274000\n' > "$SYSFS_THERMAL_ROOT/thermal_zone2/temp"

  printf 'xo_therm\n' > "$SYSFS_THERMAL_ROOT/thermal_zone3/type"
  printf 'enabled\n' > "$SYSFS_THERMAL_ROOT/thermal_zone3/mode"
  printf '35000\n' > "$SYSFS_THERMAL_ROOT/thermal_zone3/temp"

  printf 'cpu_therm\n' > "$SYSFS_THERMAL_ROOT/thermal_zone7/type"
  printf 'enabled\n' > "$SYSFS_THERMAL_ROOT/thermal_zone7/mode"
  printf '34000\n' > "$SYSFS_THERMAL_ROOT/thermal_zone7/temp"

  printf 'quiet_therm\n' > "$SYSFS_THERMAL_ROOT/thermal_zone12/type"
  printf 'enabled\n' > "$SYSFS_THERMAL_ROOT/thermal_zone12/mode"
  printf '33000\n' > "$SYSFS_THERMAL_ROOT/thermal_zone12/temp"
}
