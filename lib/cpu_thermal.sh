#!/system/bin/sh
# Lite-Nabu v2.3.0 — Dynamic CPU/GPU Frequency & Thermal Control Engine
# Strict POSIX sh / Android mksh compatible (zero bashisms, zero hardcoded IDs).
# Requires lib/common.sh to be sourced first (or sources it relative to self).

if ! command -v is_uint >/dev/null 2>&1; then
  . "${MODDIR:-${0%/*}}/lib/common.sh"
fi

CPU_POLICIES=""
CPU_VALID_POLICIES=""
CPU_INVALID_POLICIES=""
CPU_ENGINE_DISABLED=0

THERMAL_ZONE_PATH=""
THERMAL_ZONE_TYPE=""
CURRENT_TIER=0

GPU_AVAILABLE=0
BASE_GPU=""
PRE_CAP_GPU=""
LAST_GPU_CAP=""
GPU_AVAIL_FREQS=""
GPU_EFF_VENDOR_MAX=""
GPU_MAX_PWRLEVEL=""

: "${BASELINE_FILE:=${RUN_DIR}/nabu_thermal_baseline.conf}"

# ── Per-Policy Scalar State Accessors (Numeric IDs Only) ─────────────────────

set_policy_var() {
  local pid field val
  pid="$1"
  field="$2"
  val="$3"
  is_uint "$pid" || return 1
  case "$field" in
    PATH|HW_MAX|HW_MIN|BOOT_MAX|PRE_CAP|LAST_CAP|CLUSTER|STATUS|AVAIL|BACKOFF_TARGET|BACKOFF_UNTIL) ;;
    *) return 1 ;;
  esac
  eval "CPU_${field}_${pid}=\"\$val\""
}

get_policy_var() {
  local pid field val
  pid="$1"
  field="$2"
  is_uint "$pid" || return 1
  case "$field" in
    PATH|HW_MAX|HW_MIN|BOOT_MAX|PRE_CAP|LAST_CAP|CLUSTER|STATUS|AVAIL|BACKOFF_TARGET|BACKOFF_UNTIL) ;;
    *) return 1 ;;
  esac
  eval "val=\"\${CPU_${field}_${pid}:-}\""
  printf '%s' "$val"
}

_sort_numeric_list() {
  local list item sorted new_list inserted existing
  list="$1"
  sorted=""
  for item in $list; do
    is_uint "$item" || continue
    new_list=""
    inserted=0
    for existing in $sorted; do
      if [ "$inserted" -eq 0 ] && [ "$item" -lt "$existing" ]; then
        new_list="${new_list}${new_list:+ }${item}"
        inserted=1
      fi
      new_list="${new_list}${new_list:+ }${existing}"
    done
    if [ "$inserted" -eq 0 ]; then
      new_list="${new_list}${new_list:+ }${item}"
    fi
    sorted="$new_list"
  done
  printf '%s' "$sorted"
}

# ── Dynamic CPU Policy Discovery & Fail-Closed Isolation ─────────────────────

discover_cpu_policies() {
  local pdir base pid raw_pids hw_max hw_min sc_min sc_max avail err_logged

  CPU_POLICIES=""
  CPU_VALID_POLICIES=""
  CPU_INVALID_POLICIES=""
  CPU_ENGINE_DISABLED=0

  if [ ! -d "$SYSFS_CPU_ROOT" ]; then
    CPU_ENGINE_DISABLED=1
    log_msg "ERROR" "CPU cpufreq root missing: $SYSFS_CPU_ROOT — thermal writes disabled (fail-closed)"
    return 1
  fi

  raw_pids=""
  for pdir in "$SYSFS_CPU_ROOT"/policy*; do
    [ -d "$pdir" ] || continue
    base="${pdir##*/}"
    pid="${base#policy}"
    is_uint "$pid" || continue
    pid=$(normalize_uint "$pid")
    raw_pids="${raw_pids}${raw_pids:+ }${pid}"
  done

  CPU_POLICIES=$(_sort_numeric_list "$raw_pids")

  for pid in $CPU_POLICIES; do
    pdir="$SYSFS_CPU_ROOT/policy$pid"
    hw_max=$(read_sysfs_val "$pdir/cpuinfo_max_freq" 2>/dev/null || true)
    hw_min=$(read_sysfs_val "$pdir/cpuinfo_min_freq" 2>/dev/null || true)
    sc_min=$(read_sysfs_val "$pdir/scaling_min_freq" 2>/dev/null || true)
    sc_max=$(read_sysfs_val "$pdir/scaling_max_freq" 2>/dev/null || true)

    if ! is_uint "$hw_max" || ! is_uint "$hw_min" || ! is_uint "$sc_min" || ! is_uint "$sc_max" || \
       [ "$hw_max" -le 0 ] || [ "$hw_max" -lt "$hw_min" ]; then
      set_policy_var "$pid" STATUS "UNINSPECTABLE"
      set_policy_var "$pid" PATH "$pdir"
      CPU_INVALID_POLICIES="${CPU_INVALID_POLICIES}${CPU_INVALID_POLICIES:+ }${pid}"
      eval "err_logged=\"\${_NABU_CPU_ERR_${pid}:-0}\""
      if [ "$err_logged" -eq 0 ]; then
        log_msg "ERROR" "CPU policy${pid} is UNINSPECTABLE (missing/invalid cpufreq sysfs) — skipping writes for this policy"
        eval "_NABU_CPU_ERR_${pid}=1"
      fi
      continue
    fi

    hw_max=$(normalize_uint "$hw_max")
    hw_min=$(normalize_uint "$hw_min")
    set_policy_var "$pid" STATUS "VALID"
    set_policy_var "$pid" PATH "$pdir"
    set_policy_var "$pid" HW_MAX "$hw_max"
    set_policy_var "$pid" HW_MIN "$hw_min"

    avail=$(read_sysfs_val "$pdir/scaling_available_frequencies" 2>/dev/null || true)
    set_policy_var "$pid" AVAIL "$avail"

    CPU_VALID_POLICIES="${CPU_VALID_POLICIES}${CPU_VALID_POLICIES:+ }${pid}"
  done

  if [ -z "$CPU_VALID_POLICIES" ]; then
    CPU_ENGINE_DISABLED=1
    log_msg "ERROR" "Zero valid CPU policies under $SYSFS_CPU_ROOT — thermal writes disabled (fail-closed)"
    return 1
  fi

  return 0
}

# ── Dynamic Cluster Mapping ──────────────────────────────────────────────────

classify_cpu_policies() {
  local pid hw_max sorted_pids new_list inserted existing ex_max count idx role summary

  [ -n "$CPU_VALID_POLICIES" ] || return 1

  sorted_pids=""
  for pid in $CPU_VALID_POLICIES; do
    hw_max=$(get_policy_var "$pid" HW_MAX)
    new_list=""
    inserted=0
    for existing in $sorted_pids; do
      ex_max=$(get_policy_var "$existing" HW_MAX)
      if [ "$inserted" -eq 0 ] && [ "$hw_max" -lt "$ex_max" ]; then
        new_list="${new_list}${new_list:+ }${pid}"
        inserted=1
      fi
      new_list="${new_list}${new_list:+ }${existing}"
    done
    if [ "$inserted" -eq 0 ]; then
      new_list="${new_list}${new_list:+ }${pid}"
    fi
    sorted_pids="$new_list"
  done

  count=0
  for pid in $sorted_pids; do
    count=$((count + 1))
  done

  idx=0
  summary=""
  for pid in $sorted_pids; do
    idx=$((idx + 1))
    if [ "$count" -eq 1 ]; then
      role="little"
    elif [ "$count" -eq 2 ]; then
      if [ "$idx" -eq 1 ]; then
        role="little"
      else
        role="big"
      fi
    else
      if [ "$idx" -eq 1 ]; then
        role="little"
      elif [ "$idx" -eq "$count" ]; then
        role="prime"
      else
        role="big"
      fi
    fi
    set_policy_var "$pid" CLUSTER "$role"
    hw_max=$(get_policy_var "$pid" HW_MAX)
    summary="${summary}${summary:+, }policy${pid}=${role}(${hw_max})"
  done

  log_msg "INFO" "CPU cluster mapping: ${summary}"
  return 0
}

# ── Dynamic Thermal Sensor Discovery & Reading ───────────────────────────────

read_thermal_mc() {
  local tz mode raw mag val
  tz="${1:-$THERMAL_ZONE_PATH}"
  [ -n "$tz" ] && [ -d "$tz" ] || return 1

  if [ -r "$tz/mode" ]; then
    mode=$(read_sysfs_val "$tz/mode" 2>/dev/null || true)
    if [ "$mode" = "disabled" ]; then
      return 1
    fi
  fi

  raw=$(read_sysfs_val "$tz/temp" 2>/dev/null || true)
  raw=$(normalize_int "$raw" 2>/dev/null || true)
  is_int "$raw" || return 1

  mag="${raw#-}"
  [ "${#mag}" -le 9 ] || return 1

  # Normalize degrees Celsius (0 < val < 1000) to millidegrees Celsius
  if [ "$raw" -gt 0 ] && [ "$raw" -lt 1000 ]; then
    val=$((raw * 1000))
  else
    val="$raw"
  fi

  # Reject sentinel values (<= -100000 or >= 150000 mC)
  if [ "$val" -le -100000 ] || [ "$val" -ge 150000 ]; then
    return 1
  fi

  printf '%s\n' "$val"
  return 0
}

find_thermal_sensor() {
  local cand tz ztype zbase zid raw_zids sorted_zids

  THERMAL_ZONE_PATH=""
  THERMAL_ZONE_TYPE=""

  if [ ! -d "$SYSFS_THERMAL_ROOT" ]; then
    log_msg "WARN" "Thermal sysfs root missing: $SYSFS_THERMAL_ROOT"
    return 1
  fi

  raw_zids=""
  for tz in "$SYSFS_THERMAL_ROOT"/thermal_zone*; do
    [ -d "$tz" ] || continue
    zbase="${tz##*/}"
    zid="${zbase#thermal_zone}"
    is_uint "$zid" || continue
    zid=$(normalize_uint "$zid")
    raw_zids="${raw_zids}${raw_zids:+ }${zid}"
  done
  sorted_zids=$(_sort_numeric_list "$raw_zids")

  for cand in quiet_therm cpu_therm battery xo_therm; do
    for zid in $sorted_zids; do
      tz="$SYSFS_THERMAL_ROOT/thermal_zone$zid"
      ztype=$(read_sysfs_val "$tz/type" 2>/dev/null || true)
      if [ "$ztype" = "$cand" ] && read_thermal_mc "$tz" >/dev/null 2>&1; then
        THERMAL_ZONE_PATH="$tz"
        THERMAL_ZONE_TYPE="$ztype"
        log_msg "INFO" "Thermal sensor resolved: $tz ($ztype)"
        return 0
      fi
    done
  done

  # Fallback: first enabled valid zone
  for zid in $sorted_zids; do
    tz="$SYSFS_THERMAL_ROOT/thermal_zone$zid"
    if read_thermal_mc "$tz" >/dev/null 2>&1; then
      ztype=$(read_sysfs_val "$tz/type" 2>/dev/null || echo "unknown")
      THERMAL_ZONE_PATH="$tz"
      THERMAL_ZONE_TYPE="$ztype"
      log_msg "INFO" "Thermal sensor fallback resolved: $tz ($ztype)"
      return 0
    fi
  done

  log_msg "WARN" "No valid thermal sensor found under $SYSFS_THERMAL_ROOT"
  return 1
}

# ── Baseline Persistence & Capture ───────────────────────────────────────────

_save_baseline_state() {
  local boot_id tmp pid hw_max boot_max pre_cap last_cap cluster
  [ -n "$BASELINE_FILE" ] || return 0
  boot_id=$(get_boot_id)
  tmp="${BASELINE_FILE}.tmp.$$"

  case "$BASELINE_FILE" in
    */*)
      mkdir -p "${BASELINE_FILE%/*}" 2>/dev/null || true
      ;;
  esac

  {
    printf 'BASELINE_BOOT_ID="%s"\n' "$boot_id"
    printf 'CPU_POLICIES="%s"\n' "$CPU_POLICIES"
    printf 'CPU_VALID_POLICIES="%s"\n' "$CPU_VALID_POLICIES"
    for pid in $CPU_VALID_POLICIES; do
      hw_max=$(get_policy_var "$pid" HW_MAX)
      boot_max=$(get_policy_var "$pid" BOOT_MAX)
      pre_cap=$(get_policy_var "$pid" PRE_CAP)
      last_cap=$(get_policy_var "$pid" LAST_CAP)
      cluster=$(get_policy_var "$pid" CLUSTER)
      printf 'CPU_HW_MAX_%s="%s"\n' "$pid" "$hw_max"
      printf 'CPU_BOOT_MAX_%s="%s"\n' "$pid" "$boot_max"
      printf 'CPU_PRE_CAP_%s="%s"\n' "$pid" "$pre_cap"
      printf 'CPU_LAST_CAP_%s="%s"\n' "$pid" "$last_cap"
      printf 'CPU_CLUSTER_%s="%s"\n' "$pid" "$cluster"
    done
    printf 'BASE_GPU="%s"\n' "$BASE_GPU"
    printf 'PRE_CAP_GPU="%s"\n' "$PRE_CAP_GPU"
    printf 'LAST_GPU_CAP="%s"\n' "$LAST_GPU_CAP"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }

  mv -f "$tmp" "$BASELINE_FILE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  return 0
}

_load_baseline_state_if_current_boot() {
  local cur_boot saved_boot line
  [ -f "$BASELINE_FILE" ] && [ -r "$BASELINE_FILE" ] || return 1
  cur_boot=$(get_boot_id)
  [ "$cur_boot" = "unknown" ] && return 1

  saved_boot=""
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(strip_ws "$line")
    case "$line" in
      BASELINE_BOOT_ID=*)
        saved_boot="${line#BASELINE_BOOT_ID=}"
        saved_boot="${saved_boot#\"}"
        saved_boot="${saved_boot%\"}"
        saved_boot="${saved_boot#\'}"
        saved_boot="${saved_boot%\'}"
        break
        ;;
    esac
  done < "$BASELINE_FILE"

  [ "$saved_boot" = "$cur_boot" ] || return 1
  . "$BASELINE_FILE" 2>/dev/null || return 1
  return 0
}

_probe_gpu_sysfs() {
  local raw_gpu devfreq_max pwrlevel
  GPU_AVAILABLE=0
  GPU_EFF_VENDOR_MAX=""
  GPU_MAX_PWRLEVEL=""

  if [ -f "$SYSFS_GPU_DIR/max_gpuclk" ] && [ -f "$SYSFS_GPU_DIR/gpu_available_frequencies" ]; then
    raw_gpu=$(read_sysfs_val "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true)
    GPU_AVAIL_FREQS=$(read_sysfs_val "$SYSFS_GPU_DIR/gpu_available_frequencies" 2>/dev/null || true)
    if is_uint "$raw_gpu" && [ "$raw_gpu" -gt 0 ]; then
      raw_gpu=$(normalize_uint "$raw_gpu")
      GPU_AVAILABLE=1
      GPU_EFF_VENDOR_MAX="$raw_gpu"

      if [ -r "$SYSFS_GPU_DIR/devfreq/max_freq" ]; then
        devfreq_max=$(read_sysfs_val "$SYSFS_GPU_DIR/devfreq/max_freq" 2>/dev/null || true)
        if is_uint "$devfreq_max" && [ "$devfreq_max" -gt 0 ]; then
          devfreq_max=$(normalize_uint "$devfreq_max")
          if [ "$devfreq_max" -lt "$GPU_EFF_VENDOR_MAX" ]; then
            GPU_EFF_VENDOR_MAX="$devfreq_max"
          fi
        fi
      fi

      if [ -r "$SYSFS_GPU_DIR/max_pwrlevel" ]; then
        pwrlevel=$(read_sysfs_val "$SYSFS_GPU_DIR/max_pwrlevel" 2>/dev/null || true)
        is_uint "$pwrlevel" && GPU_MAX_PWRLEVEL=$(normalize_uint "$pwrlevel")
      fi
    fi
  fi
}

capture_baseline_frequencies() {
  local pid pdir hw_max sc_max sc_min loaded_same_boot saved_pre saved_last saved_boot_max
  local summary

  if [ -z "$CPU_VALID_POLICIES" ]; then
    discover_cpu_policies || return 1
    classify_cpu_policies || return 1
  fi

  loaded_same_boot=0
  if _load_baseline_state_if_current_boot; then
    loaded_same_boot=1
  fi

  summary=""
  for pid in $CPU_VALID_POLICIES; do
    pdir=$(get_policy_var "$pid" PATH)
    hw_max=$(get_policy_var "$pid" HW_MAX)
    sc_max=$(read_sysfs_val "$pdir/scaling_max_freq" 2>/dev/null || true)
    sc_min=$(read_sysfs_val "$pdir/scaling_min_freq" 2>/dev/null || true)

    if ! is_uint "$sc_max"; then
      sc_max="$hw_max"
    else
      sc_max=$(normalize_uint "$sc_max")
    fi
    if ! is_uint "$sc_min"; then
      sc_min=$(get_policy_var "$pid" HW_MIN)
    else
      sc_min=$(normalize_uint "$sc_min")
    fi

    if [ "$sc_max" -lt "$hw_max" ]; then
      log_msg "WARN" "policy${pid} startup scaling_max_freq (${sc_max}) < cpuinfo_max_freq (${hw_max})"
    fi

    if [ "$loaded_same_boot" -eq 1 ]; then
      saved_boot_max=$(get_policy_var "$pid" BOOT_MAX)
      saved_pre=$(get_policy_var "$pid" PRE_CAP)
      saved_last=$(get_policy_var "$pid" LAST_CAP)
      # Keep prior boot's pre_cap if our own daemon cap is still applied
      if is_uint "$saved_last" && [ "$sc_max" -eq "$saved_last" ] && is_uint "$saved_pre" && [ "$saved_pre" -le "$hw_max" ]; then
        set_policy_var "$pid" BOOT_MAX "${saved_boot_max:-$sc_max}"
        set_policy_var "$pid" PRE_CAP "$saved_pre"
        set_policy_var "$pid" LAST_CAP "$saved_last"
      else
        set_policy_var "$pid" BOOT_MAX "$sc_max"
        if [ "$sc_max" -gt "$hw_max" ]; then
          set_policy_var "$pid" PRE_CAP "$hw_max"
        else
          set_policy_var "$pid" PRE_CAP "$sc_max"
        fi
        set_policy_var "$pid" LAST_CAP ""
      fi
    else
      set_policy_var "$pid" BOOT_MAX "$sc_max"
      if [ "$sc_max" -gt "$hw_max" ]; then
        set_policy_var "$pid" PRE_CAP "$hw_max"
      else
        set_policy_var "$pid" PRE_CAP "$sc_max"
      fi
      set_policy_var "$pid" LAST_CAP ""
    fi

    summary="${summary}${summary:+, }P${pid}=$(get_policy_var "$pid" BOOT_MAX)(hw=${hw_max})"
  done

  _probe_gpu_sysfs
  if [ "$GPU_AVAILABLE" -eq 1 ]; then
    local cur_gpu
    cur_gpu=$(read_sysfs_val "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true)
    cur_gpu=$(normalize_uint "$cur_gpu")
    if [ "$loaded_same_boot" -eq 1 ] && is_uint "$LAST_GPU_CAP" && [ "$cur_gpu" -eq "$LAST_GPU_CAP" ] && is_uint "$BASE_GPU"; then
      PRE_CAP_GPU="${PRE_CAP_GPU:-$BASE_GPU}"
    else
      BASE_GPU="$cur_gpu"
      PRE_CAP_GPU="$cur_gpu"
      LAST_GPU_CAP=""
    fi
    if [ -n "$GPU_EFF_VENDOR_MAX" ] && [ "$GPU_EFF_VENDOR_MAX" -lt "$BASE_GPU" ]; then
      log_msg "INFO" "GPU vendor ceiling telemetry: max_gpuclk=${BASE_GPU}, devfreq/eff_vendor_gpu=${GPU_EFF_VENDOR_MAX}, max_pwrlevel=${GPU_MAX_PWRLEVEL:-na}"
    fi
    summary="${summary}${summary:+, }GPU=${BASE_GPU}"
  else
    BASE_GPU=""
    PRE_CAP_GPU=""
    LAST_GPU_CAP=""
    log_msg "INFO" "GPU kgsl-3d0 sysfs unavailable — skipping GPU frequency control"
  fi

  _save_baseline_state || true
  log_msg "INFO" "CPU/GPU baseline captured: ${summary}"
  return 0
}

# ── Frequency Selection & Ceiling-Only Write ─────────────────────────────────

select_valid_freq() {
  local target min_freq max_cap avail clamped best_le best_floor f

  target="$1"
  min_freq="$2"
  max_cap="$3"
  avail="${4:-}"

  is_uint "$target" || return 1
  is_uint "$min_freq" || min_freq=0
  is_uint "$max_cap" || return 1

  target=$(normalize_uint "$target")
  min_freq=$(normalize_uint "$min_freq")
  max_cap=$(normalize_uint "$max_cap")

  # Never drop below vendor floor (scaling_min_freq)
  clamped="$target"
  if [ "$clamped" -gt "$max_cap" ]; then
    clamped="$max_cap"
  fi
  if [ "$clamped" -lt "$min_freq" ]; then
    clamped="$min_freq"
  fi

  if [ -n "$avail" ]; then
    best_le=""
    best_floor=""
    for f in $avail; do
      is_uint "$f" || continue
      f=$(normalize_uint "$f")
      # Valid range respects floor and max_cap (if min_freq > max_cap, floor wins)
      if [ "$f" -lt "$min_freq" ]; then
        continue
      fi
      if [ "$max_cap" -ge "$min_freq" ] && [ "$f" -gt "$max_cap" ]; then
        continue
      fi
      if [ -z "$best_floor" ] || [ "$f" -lt "$best_floor" ]; then
        best_floor="$f"
      fi
      if [ "$f" -le "$clamped" ]; then
        if [ -z "$best_le" ] || [ "$f" -gt "$best_le" ]; then
          best_le="$f"
        fi
      fi
    done

    if [ -n "$best_le" ]; then
      clamped="$best_le"
    elif [ -n "$best_floor" ]; then
      clamped="$best_floor"
    fi
  fi

  printf '%s\n' "$clamped"
  return 0
}

apply_policy_cap() {
  local pid raw_target status pdir hw_max pre_cap avail last_cap
  local cur_max cur_min max_cap eff_target readback now backoff_target backoff_until

  pid="$1"
  raw_target="$2"

  is_uint "$pid" || return 1
  is_uint "$raw_target" || return 1

  status=$(get_policy_var "$pid" STATUS)
  if [ "$status" != "VALID" ]; then
    return 1
  fi

  pdir=$(get_policy_var "$pid" PATH)
  hw_max=$(get_policy_var "$pid" HW_MAX)
  pre_cap=$(get_policy_var "$pid" PRE_CAP)
  avail=$(get_policy_var "$pid" AVAIL)
  last_cap=$(get_policy_var "$pid" LAST_CAP)

  cur_max=$(read_sysfs_val "$pdir/scaling_max_freq" 2>/dev/null || true)
  cur_min=$(read_sysfs_val "$pdir/scaling_min_freq" 2>/dev/null || true)
  if ! is_uint "$cur_max" || ! is_uint "$cur_min"; then
    if should_log_throttled "cap_read_${pid}" 60; then
      log_msg "WARN" "policy${pid}: unable to read live scaling_min/max_freq"
    fi
    return 1
  fi
  cur_max=$(normalize_uint "$cur_max")
  cur_min=$(normalize_uint "$cur_min")

  max_cap="$hw_max"
  if is_uint "$pre_cap" && [ "$pre_cap" -gt 0 ] && [ "$pre_cap" -lt "$max_cap" ]; then
    max_cap="$pre_cap"
  fi
  if [ "$cur_min" -gt "$max_cap" ]; then
    max_cap="$cur_min"
  fi

  eff_target=$(select_valid_freq "$raw_target" "$cur_min" "$max_cap" "$avail") || return 1

  # Ceiling-only rule: never raise cur_max when vendor/HAL already capped lower
  if [ "$cur_max" -le "$eff_target" ]; then
    set_policy_var "$pid" BACKOFF_TARGET ""
    set_policy_var "$pid" BACKOFF_UNTIL ""
    return 0
  fi

  # Yield temporarily when a prior write to this same target hit a vendor readback conflict
  now=$(get_boottime_secs)
  backoff_target=$(get_policy_var "$pid" BACKOFF_TARGET)
  backoff_until=$(get_policy_var "$pid" BACKOFF_UNTIL)
  if is_uint "$backoff_target" && [ "$backoff_target" -eq "$eff_target" ] && \
     is_uint "$backoff_until" && [ "$now" -lt "$backoff_until" ]; then
    return 0
  fi
  if [ -n "$backoff_target" ] && { ! is_uint "$backoff_target" || [ "$backoff_target" -ne "$eff_target" ] || ! is_uint "$backoff_until" || [ "$now" -ge "$backoff_until" ]; }; then
    set_policy_var "$pid" BACKOFF_TARGET ""
    set_policy_var "$pid" BACKOFF_UNTIL ""
  fi

  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    log_msg "INFO" "[DRY-RUN] would cap policy${pid} scaling_max_freq: ${cur_max} -> ${eff_target}"
    return 0
  fi

  # Detect prior vendor overwrite if we had already set LAST_CAP == eff_target
  if is_uint "$last_cap" && [ "$last_cap" -eq "$eff_target" ]; then
    if should_log_throttled "vendor_conflict_${pid}" 60; then
      log_msg "WARN" "policy${pid}: external overwrite raised scaling_max_freq to ${cur_max} (above cap ${eff_target}) — re-applying"
    fi
  fi

  printf '%s\n' "$eff_target" > "$pdir/scaling_max_freq" 2>/dev/null || true
  readback=$(read_sysfs_val "$pdir/scaling_max_freq" 2>/dev/null || true)

  if ! is_uint "$readback" || [ "$readback" -gt "$eff_target" ]; then
    set_policy_var "$pid" BACKOFF_TARGET "$eff_target"
    set_policy_var "$pid" BACKOFF_UNTIL "$((now + 30))"
    if should_log_throttled "cap_conflict_${pid}" 60; then
      log_msg "WARN" "policy${pid}: cap write/readback conflict (target=${eff_target}, readback=${readback:-empty})"
    fi
    return 1
  fi

  set_policy_var "$pid" BACKOFF_TARGET ""
  set_policy_var "$pid" BACKOFF_UNTIL ""
  set_policy_var "$pid" LAST_CAP "$eff_target"
  return 0
}

# ── Thermal Tier State Machine (1°C = 1000 m°C Hysteresis) ────────────────────

compute_thermal_tier() {
  local temp_mc cur target
  temp_mc="$1"
  cur="${2:-$CURRENT_TIER}"

  is_int "$temp_mc" || { printf '%s\n' "$cur"; return 1; }
  is_uint "$cur" || cur=0
  target="$cur"

  case "$cur" in
    0)
      if [ "$temp_mc" -ge 42000 ]; then target=4
      elif [ "$temp_mc" -ge 40000 ]; then target=3
      elif [ "$temp_mc" -ge 38000 ]; then target=2
      elif [ "$temp_mc" -ge 36000 ]; then target=1
      fi
      ;;
    1)
      if [ "$temp_mc" -ge 42000 ]; then target=4
      elif [ "$temp_mc" -ge 40000 ]; then target=3
      elif [ "$temp_mc" -ge 38000 ]; then target=2
      elif [ "$temp_mc" -lt 35000 ]; then target=0
      fi
      ;;
    2)
      if [ "$temp_mc" -ge 42000 ]; then target=4
      elif [ "$temp_mc" -ge 40000 ]; then target=3
      elif [ "$temp_mc" -lt 37000 ]; then target=1
      fi
      ;;
    3)
      if [ "$temp_mc" -ge 42000 ]; then target=4
      elif [ "$temp_mc" -lt 39000 ]; then target=2
      fi
      ;;
    4)
      if [ "$temp_mc" -lt 41000 ]; then target=3
      fi
      ;;
    *)
      target=0
      ;;
  esac

  printf '%s\n' "$target"
  return 0
}

_tier_target_for_policy() {
  local tier cluster hw_max pre_cap avail nabu_freq ratio_pct
  tier="$1"
  cluster="$2"
  hw_max="$3"
  pre_cap="$4"
  avail="$5"

  case "${tier}:${cluster}" in
    1:little)
      printf '%s\n' "${pre_cap:-$hw_max}"
      return 0
      ;;
    1:big)   nabu_freq=2131200; ratio_pct=88 ;;
    1:prime) nabu_freq=2131200; ratio_pct=72 ;;
    2:little) nabu_freq=1632000; ratio_pct=91 ;;
    2:big)    nabu_freq=1920000; ratio_pct=79 ;;
    2:prime)  nabu_freq=1920000; ratio_pct=65 ;;
    3:little) nabu_freq=1478400; ratio_pct=83 ;;
    3:big)    nabu_freq=1804800; ratio_pct=75 ;;
    3:prime)  nabu_freq=1708800; ratio_pct=58 ;;
    4:little) nabu_freq=1382400; ratio_pct=77 ;;
    4:big)    nabu_freq=1401600; ratio_pct=58 ;;
    4:prime)  nabu_freq=1401600; ratio_pct=47 ;;
    *)
      printf '%s\n' "$hw_max"
      return 0
      ;;
  esac

  if [ -n "$avail" ]; then
    case " $avail " in
      *" $nabu_freq "*)
        printf '%s\n' "$nabu_freq"
        return 0
        ;;
      *)
        printf '%s\n' "$(( (hw_max * ratio_pct) / 100 ))"
        return 0
        ;;
    esac
  fi

  # No scaling_available_frequencies: use discrete nabu frequency if hw_max matches SM8150
  case "$hw_max" in
    1785600|2419200|2956800)
      printf '%s\n' "$nabu_freq"
      ;;
    *)
      printf '%s\n' "$(( (hw_max * ratio_pct) / 100 ))"
      ;;
  esac
}

apply_thermal_tier() {
  local temp_mc target_tier pid pdir hw_max cur_max cur_min pre_cap cluster avail raw_target
  local gpu_raw_target gpu_cap cur_gpu eff_gpu_target gpu_readback prev_tier

  if [ "$CPU_ENGINE_DISABLED" -eq 1 ]; then
    return 1
  fi

  if [ -z "$CPU_VALID_POLICIES" ]; then
    capture_baseline_frequencies || return 1
  fi

  if [ -n "${1:-}" ]; then
    temp_mc="$1"
    if ! is_int "$temp_mc" || [ "$temp_mc" -le -100000 ] || [ "$temp_mc" -ge 150000 ]; then
      return 1
    fi
  else
    if [ -z "$THERMAL_ZONE_PATH" ]; then
      find_thermal_sensor >/dev/null 2>&1 || true
    fi
    temp_mc=$(read_thermal_mc "$THERMAL_ZONE_PATH" 2>/dev/null || true)
    if [ -z "$temp_mc" ]; then
      if should_log_throttled "thermal_read_fail" 60; then
        log_msg "WARN" "Thermal sensor read failed (${THERMAL_ZONE_PATH:-unset}) — skipping tier update"
      fi
      return 1
    fi
  fi

  target_tier=$(compute_thermal_tier "$temp_mc" "$CURRENT_TIER")
  prev_tier="$CURRENT_TIER"

  if [ "$target_tier" -eq 0 ]; then
    if [ "$CURRENT_TIER" -ne 0 ]; then
      restore_baseline_frequencies
    fi
    CURRENT_TIER=0
    return 0
  fi

  # Sample pre_cap_max right before transitioning Tier 0 -> Tier >0
  if [ "$CURRENT_TIER" -eq 0 ]; then
    for pid in $CPU_VALID_POLICIES; do
      pdir=$(get_policy_var "$pid" PATH)
      hw_max=$(get_policy_var "$pid" HW_MAX)
      cur_max=$(read_sysfs_val "$pdir/scaling_max_freq" 2>/dev/null || true)
      cur_min=$(read_sysfs_val "$pdir/scaling_min_freq" 2>/dev/null || true)
      if is_uint "$cur_max"; then
        pre_cap=$(normalize_uint "$cur_max")
        [ "$pre_cap" -gt "$hw_max" ] && pre_cap="$hw_max"
        if is_uint "$cur_min" && [ "$pre_cap" -lt "$cur_min" ]; then
          pre_cap="$cur_min"
        fi
        set_policy_var "$pid" PRE_CAP "$pre_cap"
      fi
    done

    _probe_gpu_sysfs
    if [ "$GPU_AVAILABLE" -eq 1 ]; then
      cur_gpu=$(read_sysfs_val "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true)
      if is_uint "$cur_gpu"; then
        PRE_CAP_GPU=$(normalize_uint "$cur_gpu")
      fi
    fi
  fi

  for pid in $CPU_VALID_POLICIES; do
    cluster=$(get_policy_var "$pid" CLUSTER)
    hw_max=$(get_policy_var "$pid" HW_MAX)
    pre_cap=$(get_policy_var "$pid" PRE_CAP)
    avail=$(get_policy_var "$pid" AVAIL)
    raw_target=$(_tier_target_for_policy "$target_tier" "$cluster" "$hw_max" "$pre_cap" "$avail")
    apply_policy_cap "$pid" "$raw_target" || true
  done

  if [ "$GPU_AVAILABLE" -eq 1 ]; then
    case "$target_tier" in
      1) gpu_raw_target=585000000 ;;
      2) gpu_raw_target=499200000 ;;
      3) gpu_raw_target=427000000 ;;
      4) gpu_raw_target=345000000 ;;
      *) gpu_raw_target="${BASE_GPU:-675000000}" ;;
    esac

    _probe_gpu_sysfs
    gpu_cap="${BASE_GPU:-$gpu_raw_target}"
    if is_uint "$PRE_CAP_GPU" && [ "$PRE_CAP_GPU" -lt "$gpu_cap" ]; then
      gpu_cap="$PRE_CAP_GPU"
    fi
    if is_uint "$GPU_EFF_VENDOR_MAX" && [ "$GPU_EFF_VENDOR_MAX" -lt "$gpu_cap" ]; then
      gpu_cap="$GPU_EFF_VENDOR_MAX"
    fi

    eff_gpu_target=$(select_valid_freq "$gpu_raw_target" 0 "$gpu_cap" "$GPU_AVAIL_FREQS")
    cur_gpu=$(read_sysfs_val "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true)
    if is_uint "$cur_gpu" && [ "$cur_gpu" -gt "$eff_gpu_target" ]; then
      if [ "${DRY_RUN:-0}" -eq 1 ]; then
        log_msg "INFO" "[DRY-RUN] would cap GPU max_gpuclk: ${cur_gpu} -> ${eff_gpu_target}"
      else
        printf '%s\n' "$eff_gpu_target" > "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true
        gpu_readback=$(read_sysfs_val "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true)
        if ! is_uint "$gpu_readback" || [ "$gpu_readback" -gt "$eff_gpu_target" ]; then
          if should_log_throttled "cap_conflict_gpu" 60; then
            log_msg "WARN" "GPU cap conflict (target=${eff_gpu_target}, readback=${gpu_readback:-empty})"
          fi
        else
          LAST_GPU_CAP="$eff_gpu_target"
        fi
      fi
    fi
  fi

  CURRENT_TIER="$target_tier"
  if [ "$DRY_RUN" -ne 1 ]; then
    _save_baseline_state || true
  fi

  if [ "$target_tier" -ne "$prev_tier" ]; then
    log_msg "INFO" "Thermal transition: Tier ${prev_tier} -> Tier ${target_tier} (temp=${temp_mc} mC)"
  fi

  return 0
}

# ── Safe Baseline Restoration ────────────────────────────────────────────────

restore_baseline_frequencies() {
  local pid pdir hw_max pre_cap boot_max last_cap restore_target cur_max cur_min
  local cur_gpu gpu_restore restored_any skipped_vendor

  if [ -z "$CPU_VALID_POLICIES" ] && [ "$CPU_ENGINE_DISABLED" -eq 0 ]; then
    discover_cpu_policies >/dev/null 2>&1 || return 1
    classify_cpu_policies >/dev/null 2>&1 || true
    _probe_gpu_sysfs
    _load_baseline_state_if_current_boot >/dev/null 2>&1 || true
  fi

  restored_any=0
  skipped_vendor=0

  for pid in $CPU_VALID_POLICIES; do
    last_cap=$(get_policy_var "$pid" LAST_CAP)
    [ -n "$last_cap" ] || continue

    pdir=$(get_policy_var "$pid" PATH)
    hw_max=$(get_policy_var "$pid" HW_MAX)
    pre_cap=$(get_policy_var "$pid" PRE_CAP)
    boot_max=$(get_policy_var "$pid" BOOT_MAX)

    if is_uint "$pre_cap" && [ "$pre_cap" -gt 0 ]; then
      restore_target="$pre_cap"
    elif is_uint "$boot_max" && [ "$boot_max" -gt 0 ]; then
      restore_target="$boot_max"
    else
      restore_target="$hw_max"
    fi
    [ "$restore_target" -gt "$hw_max" ] && restore_target="$hw_max"

    cur_max=$(read_sysfs_val "$pdir/scaling_max_freq" 2>/dev/null || true)
    cur_min=$(read_sysfs_val "$pdir/scaling_min_freq" 2>/dev/null || true)
    if is_uint "$cur_min" && [ "$restore_target" -lt "$cur_min" ]; then
      restore_target="$cur_min"
    fi

    if is_uint "$cur_max" && is_uint "$last_cap"; then
      if [ "$cur_max" -eq "$last_cap" ]; then
        if [ "$restore_target" -ne "$cur_max" ]; then
          if [ "${DRY_RUN:-0}" -eq 1 ]; then
            log_msg "INFO" "[DRY-RUN] would restore policy${pid} scaling_max_freq: ${cur_max} -> ${restore_target}"
          else
            printf '%s\n' "$restore_target" > "$pdir/scaling_max_freq" 2>/dev/null || true
          fi
          restored_any=1
        fi
      elif [ "$cur_max" -lt "$last_cap" ]; then
        skipped_vendor=1
        log_msg "INFO" "policy${pid}: vendor/thermal cap (${cur_max} < ${last_cap}) active — skipping restore"
      fi
    fi

    set_policy_var "$pid" LAST_CAP ""
  done

  if [ "$GPU_AVAILABLE" -eq 1 ] && [ -n "$LAST_GPU_CAP" ]; then
    cur_gpu=$(read_sysfs_val "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true)
    gpu_restore="${PRE_CAP_GPU:-$BASE_GPU}"
    if is_uint "$cur_gpu" && is_uint "$LAST_GPU_CAP"; then
      if [ "$cur_gpu" -eq "$LAST_GPU_CAP" ]; then
        if is_uint "$gpu_restore" && [ "$gpu_restore" -ne "$cur_gpu" ]; then
          if [ "${DRY_RUN:-0}" -eq 1 ]; then
            log_msg "INFO" "[DRY-RUN] would restore GPU max_gpuclk: ${cur_gpu} -> ${gpu_restore}"
          else
            printf '%s\n' "$gpu_restore" > "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true
          fi
          restored_any=1
        fi
      else
        skipped_vendor=1
        log_msg "INFO" "GPU: vendor/external cap (${cur_gpu} != ${LAST_GPU_CAP}) preserved — skipping restore"
      fi
    fi
    LAST_GPU_CAP=""
  fi

  if [ "$restored_any" -eq 1 ] || [ "$CURRENT_TIER" -ne 0 ]; then
    log_msg "INFO" "Restored CPU/GPU frequencies from thermal Tier ${CURRENT_TIER} (vendor_preserved=${skipped_vendor})"
  fi

  CURRENT_TIER=0
  if [ "${DRY_RUN:-0}" -ne 1 ]; then
    _save_baseline_state || true
  fi
  return 0
}
