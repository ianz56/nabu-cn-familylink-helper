#!/system/bin/sh
# Lite-Nabu v2.3.0 — Boot Service Startup Script
# Strict POSIX sh / Android mksh compatible (zero bashisms, zero hardcoded IDs).

_SELF_DIR="${0%/*}"
[ "$_SELF_DIR" = "$0" ] && _SELF_DIR="."
if [ -n "${MODDIR:-}" ]; then
  MODDIR=$(CDPATH= cd -- "$MODDIR" 2>/dev/null && pwd || printf '%s' "$MODDIR")
else
  MODDIR=$(CDPATH= cd -- "$_SELF_DIR" 2>/dev/null && pwd || printf '%s' "$_SELF_DIR")
fi

: "${LOG_FILE:=$MODDIR/service.log}"

. "$MODDIR/lib/common.sh"
load_config "$MODDIR/config.conf"
. "$MODDIR/lib/user_lifecycle.sh"

MOD_VER="unknown"
if [ -r "$MODDIR/module.prop" ]; then
  MOD_VER=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | sed -n '1p')
  MOD_VER=$(strip_ws "${MOD_VER:-unknown}")
  [ -n "$MOD_VER" ] || MOD_VER="unknown"
fi

log_msg "INFO" "Nabu Global Helper service started (version=${MOD_VER}), waiting for sys.boot_completed=1..."

MAX_WAIT=120
WAITED=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; do
  sleep 2
  WAITED=$((WAITED + 2))
  if [ "$WAITED" -ge "$MAX_WAIT" ]; then
    log_msg "ERROR" "Timed out waiting for sys.boot_completed=1 after ${MAX_WAIT}s"
    exit 1
  fi
done

log_msg "INFO" "Boot completed after ~${WAITED}s — settling ${BOOT_SETTLE_SECS}s before applying settings..."
if [ "$BOOT_SETTLE_SECS" -gt 0 ]; then
  sleep "$BOOT_SETTLE_SECS"
fi

# Enable stop-user-on-switch
if [ "${DRY_RUN:-0}" -eq 1 ]; then
  log_msg "INFO" "[DRY-RUN] would run cmd activity set-stop-user-on-switch true"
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
  STOP_SWITCH_OUT=$(strip_ws "${STOP_SWITCH_OUT:-}")
  log_msg "INFO" "set-stop-user-on-switch true (rc=${STOP_SWITCH_RC}): ${STOP_SWITCH_OUT:-ok}"
fi

# Refresh Rate Enforcement (60 Hz) helpers
poke_display_mode() {
  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    return 0
  fi
  cmd display set-user-preferred-display-mode "$DISPLAY_WIDTH" "$DISPLAY_HEIGHT" "$REFRESH_RATE" >/dev/null 2>&1 || true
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
  local uid
  uid="${1:-}"
  is_uint "$uid" || return 1
  uid=$(normalize_uint "$uid")

  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    log_msg "INFO" "[DRY-RUN] would apply ${REFRESH_RATE}Hz refresh lock for user ${uid}"
    return 0
  fi

  settings --user "$uid" put system peak_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
  settings --user "$uid" put system min_refresh_rate "${REFRESH_RATE}.0" >/dev/null 2>&1 || true
  settings --user "$uid" put system user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  settings --user "$uid" put system miui_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  settings --user "$uid" put secure user_refresh_rate "$REFRESH_RATE" >/dev/null 2>&1 || true
  apply_global_refresh_lock
  return 0
}

apply_refresh_all_users() {
  local users_tmp uid utype uflags state_hint markers applied
  log_msg "INFO" "Applying refresh lock (${REFRESH_RATE}Hz) for all discovered users..."
  users_tmp="${RUN_DIR}/nabu_service_users.$$.tmp"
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

  if [ "$applied" -eq 0 ]; then
    apply_refresh_lock "0"
  fi
}

apply_refresh_all_users

# Log discovered user summary
sleep 2
USERS_TMP="${RUN_DIR}/nabu_service_summary.$$.tmp"
if discover_users "$USERS_TMP"; then
  log_msg "INFO" "Discovered users after boot configuration:"
  while IFS='|' read -r u_id u_type u_flags u_state u_markers; do
    log_msg "INFO" "  user=${u_id} type=${u_type} state=${u_state} ${u_markers}"
  done < "$USERS_TMP"
fi
rm -f "$USERS_TMP" 2>/dev/null || true

# Check if auto_switch.sh daemon is already running before launching
is_daemon_running() {
  local lockfile pidfile pid flock_err
  lockfile="${RUN_DIR}/nabu_auto_switch.lock"
  pidfile="${RUN_DIR}/nabu_auto_switch.pid"

  if [ -e "$lockfile" ] && _flock_fd_works "$RUN_DIR"; then
    flock_err=$(
      if exec 9>>"$lockfile" 2>/dev/null; then
        flock -n 9 2>&1
        printf '__RC=%s__\n' "$?"
      else
        printf '__RC=SKIP__\n'
      fi
    )
    case "$flock_err" in
      *"__RC=0__"*)
        ;;
      *"__RC=SKIP__"*|*[Bb]ad\ file*|*EBADF*|*[Ii]nvalid*)
        _NABU_FLOCK_FD_CAPABLE=0
        ;;
      *)
        return 0
        ;;
    esac
  fi

  if [ -r "$pidfile" ]; then
    pid=$(read_sysfs_val "$pidfile" 2>/dev/null || true)
    if [ -n "$pid" ] && _is_pid_active "$pid" "auto_switch.sh"; then
      return 0
    fi
  fi

  if [ -r "$lockfile" ]; then
    pid=$(read_sysfs_val "$lockfile" 2>/dev/null || true)
    if [ -n "$pid" ] && _is_pid_active "$pid" "auto_switch.sh"; then
      return 0
    fi
  fi

  return 1
}

if [ -f "$MODDIR/auto_switch.sh" ]; then
  if is_daemon_running; then
    log_msg "INFO" "auto_switch.sh daemon already running — skipping duplicate launch"
  else
    log_msg "INFO" "Starting auto_switch.sh daemon..."
    close_inherited_lock_fd
    if command -v setsid >/dev/null 2>&1; then
      setsid sh "$MODDIR/auto_switch.sh" </dev/null >/dev/null 2>&1 &
    elif command -v nohup >/dev/null 2>&1; then
      nohup sh "$MODDIR/auto_switch.sh" </dev/null >/dev/null 2>&1 &
    else
      sh "$MODDIR/auto_switch.sh" </dev/null >/dev/null 2>&1 &
    fi
    log_msg "INFO" "auto_switch.sh daemon launched (PID: $!)"
  fi
fi
