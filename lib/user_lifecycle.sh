#!/system/bin/sh
# Lite-Nabu v2.3.0 — Dynamic Secondary User Discovery & Safe Lifecycle Engine
# Strict POSIX sh / Android mksh compatible (zero bashisms, zero hardcoded user IDs).
# Requires lib/common.sh to be sourced first (or sources it relative to self).

if ! command -v is_uint >/dev/null 2>&1; then
  . "${MODDIR:-${0%/*}}/lib/common.sh"
fi

DISCOVERED_USERS_FILE=""

# ── Foreground User Detection ────────────────────────────────────────────────

get_current_user() {
  local uid
  uid=$(cmd activity get-current-user 2>/dev/null || true)
  uid=$(strip_ws "${uid:-}")
  if is_uint "$uid"; then
    normalize_uint "$uid"
    printf '\n'
    return 0
  fi

  uid=$(am get-current-user 2>/dev/null || true)
  uid=$(strip_ws "${uid:-}")
  if is_uint "$uid"; then
    normalize_uint "$uid"
    printf '\n'
    return 0
  fi

  return 1
}

# ── Dynamic User Discovery ───────────────────────────────────────────────────

_infer_pm_user_type() {
  local uid hex_flags flags_int
  uid="$1"
  hex_flags="$2"

  if [ "$uid" -eq 0 ]; then
    printf '%s' "full.SYSTEM"
    return 0
  fi

  case "$hex_flags" in
    ""|*[!0-9a-fA-F]*)
      printf '%s' "full.SECONDARY"
      return 0
      ;;
  esac

  flags_int=$((0x${hex_flags}))
  if [ $((flags_int & 32)) -ne 0 ]; then
    printf '%s' "profile.MANAGED"
  elif [ $((flags_int & 4096)) -ne 0 ]; then
    printf '%s' "profile.GENERIC"
  elif [ $((flags_int & 4)) -ne 0 ]; then
    printf '%s' "full.GUEST"
  elif [ $((flags_int & 8)) -ne 0 ]; then
    printf '%s' "full.RESTRICTED"
  elif [ $((flags_int & 512)) -ne 0 ]; then
    printf '%s' "full.DEMO"
  else
    printf '%s' "full.SECONDARY"
  fi
}

discover_users() {
  local out_file raw_tmp line uid utype after_flags uflags markers state_hint hex_flags count
  out_file="${1:-${RUN_DIR}/nabu_users.$$.tmp}"
  raw_tmp="${RUN_DIR}/nabu_users_raw.$$.tmp"

  case "$out_file" in
    */*) mkdir -p "${out_file%/*}" 2>/dev/null || true ;;
  esac
  mkdir -p "$RUN_DIR" 2>/dev/null || true

  : > "$out_file" 2>/dev/null || return 1
  count=0

  # Primary: cmd user list -v
  if cmd user list -v > "$raw_tmp" 2>/dev/null; then
    while IFS= read -r line; do
      line=$(strip_ws "$line")
      case "$line" in
        *id=*type=*) ;;
        *) continue ;;
      esac

      uid=$(printf '%s\n' "$line" | sed -n 's/.*[: ]id=\([0-9][0-9]*\)[^0-9].*/\1/p')
      if [ -z "$uid" ]; then
        uid=$(printf '%s\n' "$line" | sed -n 's/^id=\([0-9][0-9]*\)[^0-9].*/\1/p')
      fi
      is_uint "$uid" || continue
      uid=$(normalize_uint "$uid")

      utype=$(printf '%s\n' "$line" | sed -n 's/.*type=\([^, ]*\).*/\1/p')
      utype="${utype%,}"
      [ -n "$utype" ] || continue

      uflags=""
      markers=""
      case "$line" in
        *flags=*)
          after_flags="${line#*flags=}"
          uflags="${after_flags%% *}"
          uflags="${uflags%,}"
          if [ "$after_flags" != "$uflags" ]; then
            markers=$(strip_ws "${after_flags#"$uflags"}")
          fi
          ;;
        *)
          after_flags="${line#*type=}"
          after_flags="${after_flags#"$utype"}"
          after_flags="${after_flags#,}"
          markers=$(strip_ws "$after_flags")
          ;;
      esac

      case "$markers" in
        *"(running)"*) state_hint="running" ;;
        *) state_hint="stopped" ;;
      esac

      printf '%s|%s|%s|%s|%s\n' "$uid" "$utype" "$uflags" "$state_hint" "$markers" >> "$out_file"
      count=$((count + 1))
    done < "$raw_tmp"
  fi

  # Fallback: pm list users
  if [ "$count" -eq 0 ]; then
    if pm list users > "$raw_tmp" 2>/dev/null; then
      while IFS= read -r line; do
        line=$(strip_ws "$line")
        case "$line" in
          *UserInfo{*) ;;
          *) continue ;;
        esac

        uid=$(printf '%s\n' "$line" | sed -n 's/.*UserInfo{\([0-9][0-9]*\):.*/\1/p')
        is_uint "$uid" || continue
        uid=$(normalize_uint "$uid")

        hex_flags=$(printf '%s\n' "$line" | sed -n 's/.*UserInfo{[0-9]*:.*:\([0-9a-fA-F]*\)}.*/\1/p')
        utype=$(_infer_pm_user_type "$uid" "$hex_flags")
        case "$line" in
          *running*) state_hint="running" ;;
          *) state_hint="stopped" ;;
        esac

        printf '%s|%s|%s|%s|%s\n' "$uid" "$utype" "$hex_flags" "$state_hint" "" >> "$out_file"
        count=$((count + 1))
      done < "$raw_tmp"
    fi
  fi

  rm -f "$raw_tmp" 2>/dev/null || true
  DISCOVERED_USERS_FILE="$out_file"
  [ "$count" -gt 0 ]
}

# ── Secondary User Eligibility Verification ──────────────────────────────────

is_eligible_secondary_user() {
  local uid utype uflags guest_matched
  uid="${1:-}"
  utype="${2:-}"
  uflags="${3:-}"

  is_uint "$uid" || return 1
  uid=$(normalize_uint "$uid")

  # Never touch User 0
  if [ "$uid" -eq 0 ]; then
    return 1
  fi

  guest_matched=0
  # Reject system, headless, profiles, demo, restricted
  case "$utype" in
    ""|*SYSTEM*|*system*|*HEADLESS*|*headless*)
      return 1
      ;;
    profile.*|PROFILE.*|*MANAGED*|*CLONE*|*PRIVATE*|*COMMUNAL*|*SUPERVISING*)
      return 1
      ;;
    *DEMO*|*demo*|*RESTRICTED*|*restricted*)
      return 1
      ;;
    *GUEST*|*guest*)
      [ "${ALLOW_STOP_GUEST:-0}" -eq 1 ] || return 1
      guest_matched=1
      ;;
  esac

  if [ -n "$uflags" ]; then
    case "$uflags" in
      *SYSTEM*|*MANAGED_PROFILE*|*CLONE_PROFILE*|*PRIVATE_PROFILE*|*DEMO*|*RESTRICTED*)
        return 1
        ;;
      *GUEST*)
        [ "${ALLOW_STOP_GUEST:-0}" -eq 1 ] || return 1
        ;;
    esac
  fi

  if [ "$guest_matched" -eq 1 ]; then
    return 0
  fi

  case "$utype" in
    full.SECONDARY|*SECONDARY*|*secondary*)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# ── User Lifecycle State Detection ───────────────────────────────────────────

get_user_lifecycle_state() {
  local uid stopped_out state_out
  uid="${1:-}"

  if ! is_uint "$uid"; then
    printf '%s\n' "UNKNOWN"
    return 1
  fi
  uid=$(normalize_uint "$uid")

  stopped_out=$(cmd activity is-user-stopped "$uid" 2>/dev/null || true)
  stopped_out=$(strip_ws "$stopped_out")

  state_out=$(cmd activity get-started-user-state "$uid" 2>/dev/null || true)
  state_out=$(strip_ws "$state_out")

  case "$state_out" in
    *STOPPING*)
      printf '%s\n' "STOPPING"
      return 0
      ;;
    *BOOTING*)
      printf '%s\n' "BOOTING"
      return 0
      ;;
    *RUNNING_UNLOCKED*)
      printf '%s\n' "RUNNING_UNLOCKED"
      return 0
      ;;
    *RUNNING_LOCKED*)
      printf '%s\n' "RUNNING_LOCKED"
      return 0
      ;;
  esac

  case "$stopped_out" in
    true)
      printf '%s\n' "STOPPED"
      return 0
      ;;
    false)
      case "$state_out" in
        *UNLOCKED*) printf '%s\n' "RUNNING_UNLOCKED" ;;
        *RUNNING*|*LOCKED*) printf '%s\n' "RUNNING_LOCKED" ;;
        *) printf '%s\n' "UNKNOWN" ;;
      esac
      return 0
      ;;
  esac

  printf '%s\n' "UNKNOWN"
  return 0
}

# ── Per-User Stop Lock Helpers (FD 8, Separate from Daemon FD 9) ─────────────

_acquire_user_stop_lock() {
  local lockfile lock_dir probe_dir old_pid reclaim_dir rpid flock_err
  lockfile="$1"
  lock_dir="${lockfile%/*}"
  [ "$lock_dir" != "$lockfile" ] && [ -n "$lock_dir" ] && mkdir -p "$lock_dir" 2>/dev/null || true

  if [ "$lock_dir" != "$lockfile" ] && [ -n "$lock_dir" ]; then
    probe_dir="$lock_dir"
  else
    probe_dir="$RUN_DIR"
  fi

  if _flock_fd_works "$probe_dir"; then
    eval "exec 8>\"$lockfile\"" 2>/dev/null || return 1
    if ! flock_err=$(flock -n 8 2>&1); then
      exec 8>&- 2>/dev/null || true
      case "$flock_err" in
        *[Bb]ad\ file*|*EBADF*|*[Ii]nvalid*)
          _NABU_FLOCK_FD_CAPABLE=0
          ;;
        *)
          return 1
          ;;
      esac
    else
      return 0
    fi
  fi

  if ! ( set -C; printf '%s\n' "$$" > "$lockfile" ) 2>/dev/null; then
    reclaim_dir="${lockfile}.reclaim"
    if ! mkdir "$reclaim_dir" 2>/dev/null; then
      rpid=$(read_sysfs_val "$reclaim_dir/pid" 2>/dev/null || true)
      if [ -n "$rpid" ] && is_uint "$rpid" && ! kill -0 "$rpid" 2>/dev/null; then
        rm -rf "$reclaim_dir" 2>/dev/null || true
        mkdir "$reclaim_dir" 2>/dev/null || return 1
      else
        return 1
      fi
    fi
    printf '%s\n' "$$" > "$reclaim_dir/pid" 2>/dev/null || true

    old_pid=$(read_sysfs_val "$lockfile" 2>/dev/null || true)
    if is_uint "$old_pid" && [ "$old_pid" -ne "$$" ] && kill -0 "$old_pid" 2>/dev/null; then
      rm -rf "$reclaim_dir" 2>/dev/null || true
      return 1
    fi
    rm -f "$lockfile" 2>/dev/null || true
    if ! ( set -C; printf '%s\n' "$$" > "$lockfile" ) 2>/dev/null; then
      rm -rf "$reclaim_dir" 2>/dev/null || true
      return 1
    fi
    rm -rf "$reclaim_dir" 2>/dev/null || true
  fi
  return 0
}

_release_user_stop_lock() {
  local lockfile cur_pid
  lockfile="$1"
  exec 8>&- 2>/dev/null || true
  if [ "$_NABU_FLOCK_FD_CAPABLE" != "1" ]; then
    cur_pid=$(read_sysfs_val "$lockfile" 2>/dev/null || true)
    if [ "$cur_pid" = "$$" ]; then
      rm -f "$lockfile" 2>/dev/null || true
    fi
  fi
}

# ── Safe Bounded User Stop with Pre-Validation & STOPPED Verification ────────

stop_eligible_user() {
  local uid timeout_secs assumed_fg_user user_lock fg_user
  local reval_tmp found_rec rec_uid rec_type rec_flags rec_state rec_markers
  local matched_type matched_flags state waited verify_max is_stopped
  local stop_out rc final_state

  uid="${1:-}"
  timeout_secs="${2:-${STOP_USER_TIMEOUT:-20}}"
  assumed_fg_user="${3:-}"

  if ! is_uint "$uid"; then
    log_msg "ERROR" "stop_eligible_user: invalid user ID '$uid'"
    return 1
  fi
  uid=$(normalize_uint "$uid")
  is_uint "$timeout_secs" || timeout_secs=20

  # Hard invariant: never stop User 0
  if [ "$uid" -eq 0 ]; then
    log_msg "ERROR" "Refusing to stop User 0"
    return 1
  fi

  user_lock="${RUN_DIR}/nabu_stop_user_${uid}.lock"
  if ! _acquire_user_stop_lock "$user_lock"; then
    log_msg "INFO" "Stop already in progress for user ${uid} (lock busy)"
    return 1
  fi

  # Pre-termination revalidation: foreground user check
  if [ "${DRY_RUN:-0}" -eq 1 ] && [ -n "$assumed_fg_user" ]; then
    fg_user="$assumed_fg_user"
  else
    fg_user=$(get_current_user 2>/dev/null || true)
  fi

  if [ -z "$fg_user" ] || ! is_uint "$fg_user"; then
    log_msg "WARN" "Aborting stop of user ${uid}: unable to determine foreground user"
    _release_user_stop_lock "$user_lock"
    return 1
  fi
  fg_user=$(normalize_uint "$fg_user")

  if [ "$uid" -eq "$fg_user" ]; then
    log_msg "WARN" "Aborting stop of user ${uid}: user is currently foreground (${fg_user})"
    _release_user_stop_lock "$user_lock"
    return 1
  fi

  # Pre-termination revalidation: eligibility check
  reval_tmp="${RUN_DIR}/nabu_reval_${uid}.$$.tmp"
  matched_type=""
  matched_flags=""
  found_rec=0
  if discover_users "$reval_tmp"; then
    while IFS='|' read -r rec_uid rec_type rec_flags rec_state rec_markers; do
      if [ "$rec_uid" = "$uid" ]; then
        matched_type="$rec_type"
        matched_flags="$rec_flags"
        found_rec=1
        break
      fi
    done < "$reval_tmp"
  fi
  rm -f "$reval_tmp" 2>/dev/null || true

  if [ "$found_rec" -eq 0 ] || ! is_eligible_secondary_user "$uid" "$matched_type" "$matched_flags"; then
    log_msg "WARN" "Aborting stop of user ${uid}: ineligible or missing (found=${found_rec}, type=${matched_type:-unknown})"
    _release_user_stop_lock "$user_lock"
    return 1
  fi

  # Query lifecycle state
  state=$(get_user_lifecycle_state "$uid")

  if [ "$state" = "UNKNOWN" ]; then
    log_msg "WARN" "User ${uid} lifecycle state is UNKNOWN — re-probing after 1s"
    sleep 1
    state=$(get_user_lifecycle_state "$uid")
    if [ "$state" = "UNKNOWN" ]; then
      log_msg "WARN" "Aborting stop of user ${uid}: lifecycle state remained UNKNOWN"
      _release_user_stop_lock "$user_lock"
      return 2
    fi
  fi

  case "$state" in
    STOPPED)
      log_msg "INFO" "User ${uid} is already STOPPED"
      _release_user_stop_lock "$user_lock"
      return 0
      ;;
    STOPPING)
      log_msg "INFO" "User ${uid} is already STOPPING — waiting up to ${timeout_secs}s for STOPPED"
      if [ "${DRY_RUN:-0}" -eq 1 ]; then
        log_msg "INFO" "[DRY-RUN] would wait for STOPPED on user ${uid}"
        _release_user_stop_lock "$user_lock"
        return 0
      fi
      waited=0
      while [ "$waited" -lt "$timeout_secs" ]; do
        is_stopped=$(cmd activity is-user-stopped "$uid" 2>/dev/null || true)
        is_stopped=$(strip_ws "$is_stopped")
        if [ "$is_stopped" = "true" ]; then
          log_msg "INFO" "User ${uid} confirmed STOPPED after STOPPING (${waited}s)"
          _release_user_stop_lock "$user_lock"
          return 0
        fi
        sleep 1
        waited=$((waited + 1))
      done
      log_msg "WARN" "User ${uid} remained STOPPING after ${timeout_secs}s"
      _release_user_stop_lock "$user_lock"
      return 1
      ;;
  esac

  if [ "${DRY_RUN:-0}" -eq 1 ]; then
    log_msg "INFO" "[DRY-RUN] would execute cmd activity stop-user -w ${uid} (state=${state}, fg=${fg_user})"
    _release_user_stop_lock "$user_lock"
    return 0
  fi

  # Execute bounded stop-user -w (avoid leaking daemon FD 9 into child commands)
  if command -v timeout >/dev/null 2>&1; then
    stop_out=$(exec 9>&- 2>/dev/null; timeout "$timeout_secs" cmd activity stop-user -w "$uid" 2>&1)
    rc=$?
  else
    stop_out=$(exec 9>&- 2>/dev/null; cmd activity stop-user -w "$uid" 2>&1)
    rc=$?
  fi

  # Fallback to am stop-user if cmd activity stop-user is unsupported
  if [ "$rc" -ne 0 ]; then
    case "$stop_out" in
      *Unknown\ command*|*not\ found*|*Unsupported*)
        if command -v timeout >/dev/null 2>&1; then
          stop_out=$(exec 9>&- 2>/dev/null; timeout "$timeout_secs" am stop-user "$uid" 2>&1)
          rc=$?
        else
          stop_out=$(exec 9>&- 2>/dev/null; am stop-user "$uid" 2>&1)
          rc=$?
        fi
        ;;
    esac
  fi

  stop_out=$(strip_ws "$stop_out")
  log_msg "INFO" "stop-user ${uid} (rc=${rc}): ${stop_out:-ok}"

  # Poll cmd activity is-user-stopped until confirmed true (never trust rc==0 alone)
  verify_max="${STOP_VERIFY_TIMEOUT:-15}"
  is_uint "$verify_max" || verify_max=15
  waited=0
  while [ "$waited" -le "$verify_max" ]; do
    is_stopped=$(cmd activity is-user-stopped "$uid" 2>/dev/null || true)
    is_stopped=$(strip_ws "$is_stopped")
    if [ "$is_stopped" = "true" ]; then
      log_msg "INFO" "Confirmed user ${uid} is STOPPED (verified in ${waited}s)"
      _release_user_stop_lock "$user_lock"
      return 0
    fi
    [ "$waited" -ge "$verify_max" ] && break
    sleep 1
    waited=$((waited + 1))
  done

  final_state=$(get_user_lifecycle_state "$uid")
  log_msg "ERROR" "Failed to confirm user ${uid} STOPPED within ${verify_max}s (state=${final_state})"
  _release_user_stop_lock "$user_lock"
  return 1
}
