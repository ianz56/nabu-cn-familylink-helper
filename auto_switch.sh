#!/system/bin/sh
# Lite-Nabu v2.3.0 — Auto-Switch, Thermal & 60 Hz Daemon
# Strict POSIX sh / Android mksh compatible (zero bashisms, zero hardcoded IDs).

_SELF_DIR="${0%/*}"
[ "$_SELF_DIR" = "$0" ] && _SELF_DIR="."
if [ -n "${MODDIR:-}" ]; then
  MODDIR=$(CDPATH= cd -- "$MODDIR" 2>/dev/null && pwd || printf '%s' "$MODDIR")
else
  MODDIR=$(CDPATH= cd -- "$_SELF_DIR" 2>/dev/null && pwd || printf '%s' "$_SELF_DIR")
fi

. "$MODDIR/lib/common.sh"
load_config "$MODDIR/config.conf"
. "$MODDIR/lib/cpu_thermal.sh"
. "$MODDIR/lib/user_lifecycle.sh"

_CLEANUP_DONE=0
_SLEEP_PID=""

# ── Display State Detection (Exact Precedence) ───────────────────────────────

get_display_state() {
  local wake dstate bl_val

  # 1. Primary: dumpsys power (mWakefulness=Awake|Dozing|Asleep) — piped directly to avoid ARG_MAX
  wake=$(dumpsys power 2>/dev/null | sed -n 's/.*mWakefulness=\([A-Za-z_]*\).*/\1/p' | head -n 1)
  wake=$(strip_ws "${wake:-}")
  case "$wake" in
    Awake|AWAKE|awake)
      printf '%s\n' "ON"
      return 0
      ;;
    Dozing|DOZING|dozing)
      printf '%s\n' "DOZING"
      return 0
      ;;
    Asleep|ASLEEP|asleep)
      printf '%s\n' "OFF"
      return 0
      ;;
  esac

  # 2. Fallback: dumpsys display (mScreenState=ON|OFF|DOZE*) — piped directly to avoid ARG_MAX
  dstate=$(dumpsys display 2>/dev/null | sed -n 's/.*mScreenState=\([A-Za-z0-9_]*\).*/\1/p' | head -n 1)
  dstate=$(strip_ws "${dstate:-}")
  case "$dstate" in
    ON|on)
      printf '%s\n' "ON"
      return 0
      ;;
    OFF|off)
      printf '%s\n' "OFF"
      return 0
      ;;
    DOZE*|doze*)
      printf '%s\n' "DOZING"
      return 0
      ;;
  esac

  # 3. Fallback: sysfs panel0-backlight actual_brightness (>0 -> ON, 0 -> OFF)
  bl_val=$(read_sysfs_val "$SYSFS_BACKLIGHT_DIR/actual_brightness" 2>/dev/null || true)
  if is_uint "$bl_val"; then
    bl_val=$(normalize_uint "$bl_val")
    if [ "$bl_val" -gt 0 ]; then
      printf '%s\n' "ON"
      return 0
    else
      printf '%s\n' "OFF"
      return 0
    fi
  fi

  printf '%s\n' "UNKNOWN"
  return 0
}

# ── 60 Hz Refresh-Rate Enforcement ───────────────────────────────────────────

poke_display_mode() {
  local verbose
  verbose="${1:-0}"
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    return 0
  fi
  if ( exec 9>&- 2>/dev/null; cmd display set-user-preferred-display-mode "$DISPLAY_WIDTH" "$DISPLAY_HEIGHT" "$REFRESH_RATE" >/dev/null 2>&1 ); then
    [ "$verbose" -eq 1 ] && log_msg "INFO" "Display mode preference poked (${DISPLAY_WIDTH}x${DISPLAY_HEIGHT}@${REFRESH_RATE})"
  fi
  ( exec 9>&- 2>/dev/null; service call SurfaceFlinger 1035 i32 1 >/dev/null 2>&1 ) || true
}

apply_global_refresh_lock() {
  local verbose
  verbose="${1:-0}"
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    return 0
  fi
  (
    exec 9>&- 2>/dev/null
    settings put global peak_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
    settings put global min_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
    settings put global user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
    settings put global miui_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  )
  poke_display_mode "$verbose"
}

apply_refresh_lock() {
  local uid verbose prev_peak peak_rate min_rate user_rate miui_rate secure_rate global_peak
  uid="${1:-}"
  verbose="${2:-0}"

  is_uint "$uid" || return 1
  uid=$(normalize_uint "$uid")

  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    if [ "$verbose" -eq 1 ]; then
      log_msg "INFO" "[DRY-RUN] would apply ${REFRESH_RATE}Hz refresh lock for user ${uid}"
    fi
    return 0
  fi

  prev_peak=$(exec 9>&- 2>/dev/null; settings --user "$uid" get system peak_refresh_rate 2>/dev/null || true)
  prev_peak=$(strip_ws "$prev_peak")

  (
    exec 9>&- 2>/dev/null
    settings --user "$uid" put system peak_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
    settings --user "$uid" put system min_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
    settings --user "$uid" put system user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
    settings --user "$uid" put system miui_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
    settings --user "$uid" put secure user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  )

  apply_global_refresh_lock "$verbose"

  peak_rate=$(exec 9>&- 2>/dev/null; settings --user "$uid" get system peak_refresh_rate 2>/dev/null || true)
  min_rate=$(exec 9>&- 2>/dev/null; settings --user "$uid" get system min_refresh_rate 2>/dev/null || true)
  user_rate=$(exec 9>&- 2>/dev/null; settings --user "$uid" get system user_refresh_rate 2>/dev/null || true)
  miui_rate=$(exec 9>&- 2>/dev/null; settings --user "$uid" get system miui_refresh_rate 2>/dev/null || true)
  secure_rate=$(exec 9>&- 2>/dev/null; settings --user "$uid" get secure user_refresh_rate 2>/dev/null || true)
  global_peak=$(exec 9>&- 2>/dev/null; settings get global peak_refresh_rate 2>/dev/null || true)

  peak_rate=$(strip_ws "$peak_rate")
  min_rate=$(strip_ws "$min_rate")
  user_rate=$(strip_ws "$user_rate")
  miui_rate=$(strip_ws "$miui_rate")
  secure_rate=$(strip_ws "$secure_rate")
  global_peak=$(strip_ws "$global_peak")

  if [ "$peak_rate" != "${REFRESH_RATE}.0" ] && [ "$peak_rate" != "$REFRESH_RATE" ]; then
    log_msg "ERROR" "Failed to enforce refresh lock for user ${uid} (current peak: '${peak_rate}', expected: '${REFRESH_RATE}.0')"
  elif [ "$verbose" -eq 1 ]; then
    log_msg "INFO" "Refresh lock applied for user ${uid} (peak=${peak_rate}, min=${min_rate}, user=${user_rate}, miui=${miui_rate}, secure_user=${secure_rate}, global_peak=${global_peak})"
  elif [ -n "$prev_peak" ] && [ "$prev_peak" != "${REFRESH_RATE}.0" ] && [ "$prev_peak" != "$REFRESH_RATE" ]; then
    log_msg "WARN" "Refresh rate drift detected on user ${uid} (was peak=${prev_peak}) — re-enforced ${REFRESH_RATE}Hz"
  fi
  return 0
}

apply_refresh_all_users() {
  local users_tmp uid utype uflags state_hint markers applied
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    log_msg "INFO" "[DRY-RUN] would apply ${REFRESH_RATE}Hz refresh lock for all discovered users"
    return 0
  fi

  log_msg "INFO" "Applying ${REFRESH_RATE}Hz refresh lock for all users..."
  users_tmp="${RUN_DIR}/nabu_refresh_users.$$.tmp"
  applied=0
  if discover_users "$users_tmp"; then
    while IFS='|' read -r uid utype uflags state_hint markers; do
      if is_uint "$uid"; then
        apply_refresh_lock "$uid" 1
        applied=$((applied + 1))
      fi
    done < "$users_tmp"
  fi
  rm -f "$users_tmp" 2>/dev/null || true

  if [ "$applied" -eq 0 ]; then
    apply_refresh_lock "0" 1
  fi
  return 0
}

# ── User Switch & Scenario B Helpers ─────────────────────────────────────────

switch_to_user_zero() {
  local switch_out rc waited new_user verify_max
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    log_msg "INFO" "[DRY-RUN] would switch-user 0"
    return 0
  fi

  switch_out=$(exec 9>&- 2>/dev/null; cmd activity switch-user 0 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$switch_out" in
      *Unknown\ command*|*not\ found*|*Unsupported*|*"can't find"*|"")
        switch_out=$(exec 9>&- 2>/dev/null; am switch-user 0 2>&1)
        rc=$?
        ;;
    esac
  fi
  switch_out=$(strip_ws "${switch_out:-}")
  log_msg "INFO" "switch-user 0 (rc=${rc}): ${switch_out:-ok}"

  verify_max="${SWITCH_VERIFY_TIMEOUT:-15}"
  is_uint "$verify_max" || verify_max=15
  waited=0
  while [ "$waited" -le "$verify_max" ]; do
    new_user=$(get_current_user 2>/dev/null || true)
    if [ "$new_user" = "0" ]; then
      return 0
    fi
    [ "$waited" -ge "$verify_max" ] && break
    sleep 1
    waited=$((waited + 1))
  done

  log_msg "ERROR" "Auto-switch verification failed within ${verify_max}s (current_user='${new_user:-unknown}')"
  return 1
}

scan_running_secondary_users() {
  local scan_tmp uid utype uflags state_hint markers ustate running_list
  scan_tmp="${RUN_DIR}/nabu_scen_b.$$.tmp"
  running_list=""

  if discover_users "$scan_tmp"; then
    while IFS='|' read -r uid utype uflags state_hint markers; do
      if is_eligible_secondary_user "$uid" "$utype" "$uflags"; then
        ustate=$(get_user_lifecycle_state "$uid")
        if [ "$ustate" != "STOPPED" ]; then
          running_list="${running_list}${running_list:+ }${uid}"
        fi
      fi
    done < "$scan_tmp"
  fi
  rm -f "$scan_tmp" 2>/dev/null || true
  printf '%s' "$running_list"
}

# ── Clean Shutdown Trap ──────────────────────────────────────────────────────

cleanup_and_exit() {
  trap - EXIT INT TERM
  if [ "$_CLEANUP_DONE" -eq 1 ]; then
    exit 0
  fi
  _CLEANUP_DONE=1

  if [ -n "${_SLEEP_PID:-}" ]; then
    kill "$_SLEEP_PID" 2>/dev/null || true
    _SLEEP_PID=""
  fi

  rm -f "${RUN_DIR}/nabu_scen_b.$$.tmp" "${RUN_DIR}/nabu_refresh_users.$$.tmp" 2>/dev/null || true
  restore_baseline_frequencies >/dev/null 2>&1 || true
  release_singleton_lock
  log_msg "INFO" "Auto-switch daemon stopped cleanly"
  exit 0
}

# ── Main Daemon Loop ─────────────────────────────────────────────────────────

main() {
  local lock_rc init_display
  local screen_off_ts last_user last_refresh_apply last_heartbeat last_scen_b_scan
  local screen_state current_user now tz_mc temp_c elapsed prev_user
  local running_uids recheck_screen recheck_user uid loop_count max_loops

  acquire_singleton_lock "${RUN_DIR}/nabu_auto_switch.lock" "${RUN_DIR}/nabu_auto_switch.pid" "auto_switch.sh"
  lock_rc=$?
  if [ "$lock_rc" -ne 0 ]; then
    exit 0
  fi

  trap cleanup_and_exit EXIT INT TERM

  log_msg "INFO" "Auto-switch daemon started (refresh=${REFRESH_RATE}Hz, timeout=${TIMEOUT}s, poll=${POLL_INTERVAL}s, reapply=${REFRESH_REAPPLY_INTERVAL}s, dry_run=${DRY_RUN})"

  discover_cpu_policies || true
  classify_cpu_policies || true
  find_thermal_sensor || true
  capture_baseline_frequencies || true

  screen_off_ts=0
  last_user=""
  last_refresh_apply=0
  last_heartbeat=0
  last_scen_b_scan=0
  loop_count=0
  max_loops="${AUTO_SWITCH_MAX_LOOPS:-0}"
  is_uint "$max_loops" || max_loops=0

  init_display=$(get_display_state)
  if [ "$init_display" = "ON" ]; then
    apply_refresh_all_users
    last_refresh_apply=$(get_boottime_secs)
  fi

  while true; do
    screen_state=$(get_display_state)
    current_user=$(get_current_user 2>/dev/null || true)
    now=$(get_boottime_secs)

    if [ -n "$current_user" ] && is_uint "$current_user" && [ "$screen_state" != "UNKNOWN" ]; then
      # 1. Foreground user change handling
      if [ "$current_user" != "$last_user" ]; then
        log_msg "INFO" "Foreground user changed to ${current_user} (display=${screen_state})"
        if [ "$screen_state" = "ON" ]; then
          apply_refresh_lock "$current_user" 1
          last_refresh_apply="$now"
        fi

        if [ "$current_user" = "0" ]; then
          restore_baseline_frequencies || true
        fi

        if [ "$screen_off_ts" -ne 0 ]; then
          log_msg "INFO" "Timer cancelled on foreground user change (was user ${last_user}, now ${current_user})"
          screen_off_ts=0
        fi
        last_user="$current_user"
        last_scen_b_scan=0
      else
        # 2. Periodic 60Hz re-enforcement ONLY when display is ON
        if [ "$screen_state" = "ON" ] && [ $((now - last_refresh_apply)) -ge "$REFRESH_REAPPLY_INTERVAL" ]; then
          apply_refresh_lock "$current_user" 0
          last_refresh_apply="$now"
        fi
      fi

      # 3. Periodic heartbeat
      if [ $((now - last_heartbeat)) -ge "$HEARTBEAT_INTERVAL" ]; then
        tz_mc=$(read_thermal_mc "$THERMAL_ZONE_PATH" 2>/dev/null || true)
        if is_int "${tz_mc:-}"; then
          temp_c=$((tz_mc / 1000))
        else
          temp_c="na"
        fi
        log_msg "INFO" "Heartbeat: daemon active (user=${current_user}, screen=${screen_state}, temp=${temp_c}C, tier=${CURRENT_TIER}, refresh=${REFRESH_RATE}Hz)"
        last_heartbeat="$now"
      fi

      # 4. Thermal management (secondary user active -> apply_thermal_tier; User 0 -> restore)
      if [ "$current_user" != "0" ]; then
        apply_thermal_tier || true
      else
        if [ "$CURRENT_TIER" -ne 0 ]; then
          restore_baseline_frequencies || true
        fi
      fi

      # 5. Display OFF/DOZING vs ON handling (Scenario A & Scenario B)
      if [ "$screen_state" = "OFF" ] || [ "$screen_state" = "DOZING" ]; then
        if [ "$current_user" != "0" ]; then
          # ── Scenario A: Secondary user foreground while screen OFF/DOZING ──
          if [ "$screen_off_ts" -eq 0 ]; then
            screen_off_ts="$now"
            log_msg "INFO" "Screen ${screen_state} on secondary user ${current_user} — timer started (${TIMEOUT}s)"
          fi

          elapsed=$((now - screen_off_ts))
          if [ "$elapsed" -ge "$TIMEOUT" ]; then
            prev_user="$current_user"
            log_msg "INFO" "Scenario A timeout reached (${elapsed}s >= ${TIMEOUT}s) on user ${prev_user} — restoring frequencies and returning to user 0"
            restore_baseline_frequencies || true

            if [ "${DRY_RUN:-0}" -eq 1 ]; then
              log_msg "INFO" "[DRY-RUN] would execute cmd activity switch-user 0 (skipping ${SWITCH_VERIFY_TIMEOUT}s wait)"
              stop_eligible_user "$prev_user" "$STOP_USER_TIMEOUT" "0" || true
            else
              if switch_to_user_zero; then
                log_msg "INFO" "Auto-switch verified: successfully switched to user 0"
                apply_refresh_lock "0" 1
                restore_baseline_frequencies || true
                last_user="0"
                last_refresh_apply=$(get_boottime_secs)
                stop_eligible_user "$prev_user" "$STOP_USER_TIMEOUT" || true
              fi
            fi

            screen_off_ts=0
            last_scen_b_scan="$now"
          fi
        else
          # ── Scenario B: User 0 foreground while screen OFF/DOZING ──
          if [ "$last_scen_b_scan" -eq 0 ] || [ $((now - last_scen_b_scan)) -ge "$SCENARIO_B_SCAN_INTERVAL" ]; then
            running_uids=$(scan_running_secondary_users)
            last_scen_b_scan="$now"
            if [ -z "$running_uids" ]; then
              if [ "$screen_off_ts" -ne 0 ]; then
                log_msg "INFO" "No eligible running secondary users — Scenario B timer reset"
                screen_off_ts=0
              fi
            else
              if [ "$screen_off_ts" -eq 0 ]; then
                screen_off_ts="$now"
                log_msg "INFO" "Screen ${screen_state} on user 0 with running secondary user(s) [${running_uids}] — Scenario B timer started (${TIMEOUT}s)"
              fi
            fi
          fi

          if [ "$screen_off_ts" -ne 0 ]; then
            elapsed=$((now - screen_off_ts))
            if [ "$elapsed" -ge "$TIMEOUT" ]; then
              recheck_screen=$(get_display_state)
              recheck_user=$(get_current_user 2>/dev/null || true)
              if { [ "$recheck_screen" = "OFF" ] || [ "$recheck_screen" = "DOZING" ]; } && [ "$recheck_user" = "0" ]; then
                running_uids=$(scan_running_secondary_users)
                if [ -n "$running_uids" ]; then
                  log_msg "INFO" "Scenario B timeout reached (${elapsed}s >= ${TIMEOUT}s) — stopping background secondary user(s): ${running_uids}"
                  for uid in $running_uids; do
                    stop_eligible_user "$uid" "$STOP_USER_TIMEOUT" "0" || true
                  done
                fi
              else
                log_msg "INFO" "Scenario B aborted on re-verification (screen=${recheck_screen}, user=${recheck_user:-unknown})"
              fi
              screen_off_ts=0
              last_scen_b_scan="$now"
            fi
          fi
        fi
      else
        # ── Display ON: immediately cancel any active timer ──
        if [ "$screen_off_ts" -ne 0 ]; then
          log_msg "INFO" "Screen turned ON — timer cancelled (user=${current_user})"
          screen_off_ts=0
        fi
        last_scen_b_scan=0
      fi
    fi

    if [ "$max_loops" -gt 0 ]; then
      loop_count=$((loop_count + 1))
      if [ "$loop_count" -ge "$max_loops" ]; then
        break
      fi
    fi

    ( exec 9>&- 2>/dev/null; exec sleep "$POLL_INTERVAL" ) &
    _SLEEP_PID=$!
    wait "$_SLEEP_PID" 2>/dev/null || true
    _SLEEP_PID=""
  done
}

if [ "${NABU_SOURCE_ONLY:-0}" != "1" ]; then
  main "$@"
fi
