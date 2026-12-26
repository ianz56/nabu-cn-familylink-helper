#!/system/bin/sh
# Lite-Nabu v2.3.0 — Manual Action Button Script (KernelSU / Magisk / APatch)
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

# Ensure action script never holds any inherited daemon singleton lock FD
close_inherited_lock_fd

printf '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n'
printf '  Nabu Global Auto-Switch & Display\n'
printf '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n\n'

CURRENT_USER=$(get_current_user 2>/dev/null || true)

poke_display_mode() {
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    return 0
  fi
  if cmd display set-user-preferred-display-mode "$DISPLAY_WIDTH" "$DISPLAY_HEIGHT" "$REFRESH_RATE" >/dev/null 2>&1; then
    printf '    -> Display mode preference poked: %sx%s@%s\n' "$DISPLAY_WIDTH" "$DISPLAY_HEIGHT" "$REFRESH_RATE"
  fi
  service call SurfaceFlinger 1035 i32 1 >/dev/null 2>&1 || true
}

apply_global_refresh_lock() {
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    return 0
  fi
  settings put global peak_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
  settings put global min_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
  settings put global user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  settings put global miui_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  poke_display_mode
}

apply_refresh_lock() {
  local uid peak min secure
  uid="${1:-}"
  is_uint "$uid" || return 1
  uid=$(normalize_uint "$uid")

  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    printf '    [DRY-RUN] would apply %sHz refresh lock for user %s\n' "$REFRESH_RATE" "$uid"
    return 0
  fi

  settings --user "$uid" put system peak_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
  settings --user "$uid" put system min_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
  settings --user "$uid" put system user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  settings --user "$uid" put system miui_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  settings --user "$uid" put secure user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  apply_global_refresh_lock

  peak=$(strip_ws "$(settings --user "$uid" get system peak_refresh_rate 2>/dev/null || true)")
  min=$(strip_ws "$(settings --user "$uid" get system min_refresh_rate 2>/dev/null || true)")
  secure=$(strip_ws "$(settings --user "$uid" get secure user_refresh_rate 2>/dev/null || true)")
  printf '    User %s -> peak=%s, min=%s, secure=%s\n' "$uid" "$peak" "$min" "$secure"
}

apply_refresh_all_users() {
  local users_tmp uid utype uflags state_hint markers applied
  users_tmp="${RUN_DIR}/nabu_action_refresh.$$.tmp"
  applied=0
  if discover_users "$users_tmp"; then
    while IFS='|' read -r uid utype uflags state_hint markers; do
      if is_uint "$uid"; then
        apply_refresh_lock "$uid"
        applied=$((applied + 1))
      fi
    done < "$users_tmp"
  fi
  rm -f "$users_tmp" 2>/dev/null || true
  [ "$applied" -eq 0 ] && apply_refresh_lock "0"
}

# 1. Ensure stop-on-switch is enabled
if [ "${DRY_RUN:-0}" -eq 1 ]; then
  printf '[*] [DRY-RUN] would set stop-user-on-switch true\n\n'
else
  STOP_SWITCH_OUT=$(cmd activity set-stop-user-on-switch true 2>&1)
  STOP_SWITCH_RC=$?
  if [ "$STOP_SWITCH_RC" -ne 0 ]; then
    case "$STOP_SWITCH_OUT" in
      *Unknown\ command*|*not\ found*|*Unsupported*|*"can't find"*|"")
        STOP_SWITCH_OUT=$(am set-stop-user-on-switch true 2>&1)
        STOP_SWITCH_RC=$?
        ;;
    esac
  fi
  printf '[*] set-stop-user-on-switch true (rc=%s)\n' "$STOP_SWITCH_RC"
  printf '    -> %s\n\n' "$(strip_ws "${STOP_SWITCH_OUT:-ok}")"
fi

# 2. Enforce 60 Hz across all discovered users
printf '[*] Locking refresh rate to %sHz for all discovered users...\n' "$REFRESH_RATE"
apply_refresh_all_users
printf '\n'

# 3. Stop eligible background secondary users (never User 0, never current foreground user)
printf '[*] Scanning for eligible running background secondary users (fg=%s)...\n\n' "${CURRENT_USER:-unknown}"
USERS_TMP="${RUN_DIR}/nabu_action_users.$$.tmp"
if discover_users "$USERS_TMP"; then
  while IFS='|' read -r uid utype uflags state_hint markers; do
    is_uint "$uid" || continue
    if [ "$uid" -eq 0 ]; then
      printf '    User 0 (%s): protected primary user — skipped\n' "$utype"
      continue
    fi
    if [ -n "$CURRENT_USER" ] && is_uint "$CURRENT_USER" && [ "$uid" -eq "$CURRENT_USER" ]; then
      printf '    User %s (%s): active foreground user — skipped\n' "$uid" "$utype"
      continue
    fi
    if ! is_eligible_secondary_user "$uid" "$utype" "$uflags"; then
      printf '    User %s (%s): ineligible type — skipped\n' "$uid" "$utype"
      continue
    fi

    ustate=$(get_user_lifecycle_state "$uid")
    if [ "$ustate" = "STOPPED" ]; then
      printf '    User %s (%s): already STOPPED\n' "$uid" "$utype"
    else
      printf '    User %s (%s, state=%s): stopping safely...\n' "$uid" "$utype" "$ustate"
      if stop_eligible_user "$uid" "$STOP_USER_TIMEOUT"; then
        printf '    -> User %s confirmed STOPPED\n' "$uid"
      else
        printf '    -> User %s stop aborted or unconfirmed (see log)\n' "$uid"
      fi
    fi
  done < "$USERS_TMP"
else
  printf '    [WARN] Unable to discover users\n'
fi
rm -f "$USERS_TMP" 2>/dev/null || true

printf '\n[*] Re-applying %sHz refresh lock after stopping users...\n' "$REFRESH_RATE"
if [ -n "$CURRENT_USER" ] && is_uint "$CURRENT_USER" && [ "$CURRENT_USER" != "0" ]; then
  apply_refresh_lock "$CURRENT_USER"
fi
apply_refresh_lock "0"
printf '\n'

# 4. Safely restore CPU/GPU baseline frequencies (honoring LAST_CAP & vendor thermal caps)
printf '[*] Safely restoring CPU & GPU frequencies (honoring vendor thermal caps)...\n'
_probe_gpu_sysfs >/dev/null 2>&1 || true
restore_baseline_frequencies || true

if [ -n "$CPU_VALID_POLICIES" ]; then
  cpu_summary=""
  for pid in $CPU_VALID_POLICIES; do
    pdir=$(get_policy_var "$pid" PATH)
    cur_max=$(read_sysfs_val "$pdir/scaling_max_freq" 2>/dev/null || true)
    cpu_summary="${cpu_summary}${cpu_summary:+, }P${pid}=${cur_max:-na}"
  done
  if [ "$GPU_AVAILABLE" -eq 1 ]; then
    cur_gpu=$(read_sysfs_val "$SYSFS_GPU_DIR/max_gpuclk" 2>/dev/null || true)
    cpu_summary="${cpu_summary}, GPU=${cur_gpu:-na}"
  fi
  printf '    -> Current ceilings: %s\n\n' "$cpu_summary"
else
  printf '    -> CPU policies unavailable/uninspectable\n\n'
fi

# 5. Print current user status
printf '[*] Current user status:\n'
STATUS_TMP="${RUN_DIR}/nabu_action_status.$$.tmp"
if discover_users "$STATUS_TMP"; then
  while IFS='|' read -r uid utype uflags state_hint markers; do
    ustate=$(get_user_lifecycle_state "$uid")
    printf '    user=%s type=%s state=%s %s\n' "$uid" "$utype" "$ustate" "$markers"
  done < "$STATUS_TMP"
fi
rm -f "$STATUS_TMP" 2>/dev/null || true

printf '\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n'
printf '  Done!\n'
printf '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n'
