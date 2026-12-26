#!/system/bin/sh
# Lite-Nabu v2.3.0 — Common Utilities, Logging, Config, Clock & Locking
# Strict POSIX sh / Android mksh compatible (zero bashisms).

# Preserve explicit DRY_RUN=1 from caller environment across load_config
_NABU_ENV_DRY_RUN=""
if [ -n "${DRY_RUN+x}" ] && [ "$DRY_RUN" = "1" ]; then
  _NABU_ENV_DRY_RUN="1"
fi

# Overridable test seams & runtime paths
: "${SYSFS_CPU_ROOT:=/sys/devices/system/cpu/cpufreq}"
: "${SYSFS_THERMAL_ROOT:=/sys/class/thermal}"
: "${SYSFS_GPU_DIR:=/sys/class/kgsl/kgsl-3d0}"
: "${SYSFS_BACKLIGHT_DIR:=/sys/class/backlight/panel0-backlight}"
: "${PROC_UPTIME:=/proc/uptime}"
: "${PROC_BOOT_ID:=/proc/sys/kernel/random/boot_id}"
: "${RUN_DIR:=/data/local/tmp}"
: "${DRY_RUN:=0}"
: "${MAX_LOG_SIZE:=65536}"

if [ -z "${LOG_FILE:-}" ]; then
  if [ -n "${LOGFILE:-}" ]; then
    LOG_FILE="$LOGFILE"
  else
    LOG_FILE="${MODDIR:-.}/auto_switch.log"
  fi
fi

# Compiled configuration defaults
: "${TIMEOUT:=600}"
: "${POLL_INTERVAL:=5}"
: "${REFRESH_REAPPLY_INTERVAL:=30}"
: "${HEARTBEAT_INTERVAL:=600}"
: "${SCENARIO_B_SCAN_INTERVAL:=30}"
: "${REFRESH_RATE:=60}"
: "${DISPLAY_WIDTH:=1600}"
: "${DISPLAY_HEIGHT:=2560}"
: "${STOP_USER_TIMEOUT:=20}"
: "${STOP_VERIFY_TIMEOUT:=15}"
: "${SWITCH_VERIFY_TIMEOUT:=15}"
: "${BOOT_SETTLE_SECS:=10}"
: "${ALLOW_STOP_GUEST:=0}"

_NABU_LOCK_FILE=""
_NABU_PID_FILE=""
_NABU_LOCK_MODE=""
_NABU_FLOCK_FD_CAPABLE=""

# ── Pure-POSIX String & Integer Helpers ──────────────────────────────────────

is_uint() {
  case "${1:-}" in
    ""|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_int() {
  case "${1:-}" in
    ""|-) return 1 ;;
    -*)
      case "${1#-}" in
        ""|*[!0-9]*) return 1 ;;
        *) return 0 ;;
      esac
      ;;
    *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

strip_ws() {
  local s cr
  s="$1"
  cr=$(printf '\r')
  s="${s%$cr}"
  while [ "${s# }" != "$s" ] || [ "${s#	}" != "$s" ]; do
    s="${s# }"
    s="${s#	}"
  done
  while [ "${s% }" != "$s" ] || [ "${s%	}" != "$s" ]; do
    s="${s% }"
    s="${s%	}"
  done
  printf '%s' "$s"
}

normalize_uint() {
  local v
  v=$(strip_ws "$1")
  is_uint "$v" || return 1
  while [ "${v#0}" != "$v" ] && [ "$v" != "0" ]; do
    v="${v#0}"
  done
  printf '%s' "$v"
}

normalize_int() {
  local v neg mag
  v=$(strip_ws "$1")
  is_int "$v" || return 1
  case "$v" in
    -*)
      neg="-"
      mag="${v#-}"
      ;;
    *)
      neg=""
      mag="$v"
      ;;
  esac
  while [ "${mag#0}" != "$mag" ] && [ "$mag" != "0" ]; do
    mag="${mag#0}"
  done
  if [ "$mag" = "0" ]; then
    printf '%s' "0"
  else
    printf '%s' "${neg}${mag}"
  fi
}

sanitize_var_key() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9_' '_'
}

read_sysfs_val() {
  local path line
  path="$1"
  [ -r "$path" ] || return 1
  IFS= read -r line < "$path" 2>/dev/null || return 1
  line=$(strip_ws "$line")
  [ -n "$line" ] || return 1
  printf '%s\n' "$line"
}

# ── Monotonic Boottime Clock & Boot ID ───────────────────────────────────────

get_boottime_secs() {
  local secs
  if [ -r "$PROC_UPTIME" ]; then
    IFS='. ' read -r secs _ < "$PROC_UPTIME" 2>/dev/null || secs=""
    secs=$(strip_ws "${secs:-}")
    if is_uint "$secs"; then
      secs=$(normalize_uint "$secs")
      printf '%s\n' "$secs"
      return 0
    fi
  fi
  date +%s
}

get_boot_id() {
  local bid
  if [ -r "$PROC_BOOT_ID" ]; then
    IFS= read -r bid < "$PROC_BOOT_ID" 2>/dev/null || bid=""
    bid=$(strip_ws "${bid:-}")
    if [ -n "$bid" ]; then
      printf '%s\n' "$bid"
      return 0
    fi
  fi
  printf '%s\n' "unknown"
}

# ── Logging & 3-Generation Rotation ──────────────────────────────────────────

rotate_logs() {
  local max_sz cur_size
  [ -z "${LOG_FILE:-}" ] && return 0
  [ -f "$LOG_FILE" ] || return 0

  max_sz="${MAX_LOG_SIZE:-65536}"
  is_uint "$max_sz" || max_sz=65536

  cur_size=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
  cur_size=$(strip_ws "$cur_size")
  is_uint "$cur_size" || cur_size=0

  if [ "$cur_size" -ge "$max_sz" ]; then
    [ -f "${LOG_FILE}.2" ] && mv -f "${LOG_FILE}.2" "${LOG_FILE}.3" 2>/dev/null
    [ -f "${LOG_FILE}.1" ] && mv -f "${LOG_FILE}.1" "${LOG_FILE}.2" 2>/dev/null
    mv -f "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null || true
    : > "$LOG_FILE" 2>/dev/null && chmod 0644 "$LOG_FILE" 2>/dev/null || true
    printf '%s [INFO] Log rotated (archive generation created, limit: %sB)\n' \
      "$(date '+%Y-%m-%d %H:%M:%S')" "$max_sz" >> "$LOG_FILE" 2>/dev/null || true
  fi
}

log_msg() {
  local level msg log_dir
  level="INFO"
  msg="${1:-}"
  if [ $# -ge 2 ]; then
    level="$1"
    msg="$2"
  else
    case "$msg" in
      ERROR*|FAILED*|Failed*) level="ERROR" ;;
      WARN*|WARNING*) level="WARN" ;;
    esac
  fi

  [ -z "${LOG_FILE:-}" ] && return 0
  case "$LOG_FILE" in
    */*)
      log_dir="${LOG_FILE%/*}"
      [ -n "$log_dir" ] && [ ! -d "$log_dir" ] && mkdir -p "$log_dir" 2>/dev/null || true
      ;;
  esac

  rotate_logs
  printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

should_log_throttled() {
  local key min_interval safe_key var_name last_ts now diff
  key="${1:-default}"
  min_interval="${2:-60}"
  is_uint "$min_interval" || min_interval=60

  safe_key=$(sanitize_var_key "$key")
  var_name="_NABU_THROTTLE_${safe_key}"
  eval "last_ts=\"\${${var_name}:-}\""
  now=$(get_boottime_secs)

  if [ -z "$last_ts" ] || ! is_uint "$last_ts"; then
    eval "${var_name}=\"\$now\""
    return 0
  fi

  diff=$((now - last_ts))
  if [ "$diff" -lt 0 ] || [ "$diff" -ge "$min_interval" ]; then
    eval "${var_name}=\"\$now\""
    return 0
  fi

  return 1
}

# ── Configuration Loading & Validation ───────────────────────────────────────

_validate_cfg_uint() {
  local key def min_val max_val cur norm
  key="$1"
  def="$2"
  min_val="$3"
  max_val="${4:-}"

  eval "cur=\"\${${key}:-}\""
  cur=$(strip_ws "$cur")

  if ! is_uint "$cur"; then
    log_msg "WARN" "Invalid config ${key}='${cur}' (expected integer) — using default ${def}"
    eval "${key}=\"\$def\""
    return 0
  fi

  norm=$(normalize_uint "$cur")
  if [ "${#norm}" -gt 9 ]; then
    log_msg "WARN" "Invalid config ${key}='${norm}' (integer out of range) — using default ${def}"
    eval "${key}=\"\$def\""
    return 0
  fi

  if [ "$norm" -lt "$min_val" ]; then
    log_msg "WARN" "Invalid config ${key}='${norm}' (< min ${min_val}) — using default ${def}"
    eval "${key}=\"\$def\""
    return 0
  fi

  if [ -n "$max_val" ] && [ "$norm" -gt "$max_val" ]; then
    log_msg "WARN" "Invalid config ${key}='${norm}' (> max ${max_val}) — using default ${def}"
    eval "${key}=\"\$def\""
    return 0
  fi

  eval "${key}=\"\$norm\""
}

_parse_config_file_safe() {
  local conf_file line cr key val
  conf_file="$1"
  cr=$(printf '\r')

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$cr}"
    line=$(strip_ws "$line")
    case "$line" in
      ""|\#*) continue ;;
    esac

    case "$line" in
      *=*) ;;
      *)
        log_msg "WARN" "Ignoring malformed config line in ${conf_file}"
        continue
        ;;
    esac

    key="${line%%=*}"
    val="${line#*=}"

    # Strict KEY=VALUE: reject spaces or non-identifier characters in key
    case "$key" in
      ""|*[!A-Za-z0-9_]*)
        log_msg "WARN" "Ignoring invalid config key '${key}'"
        continue
        ;;
    esac

    # Reject shell metacharacters / command substitution in value
    case "$val" in
      *[\$\`\;\|\&\(\)\<\>]*)
        log_msg "WARN" "Rejecting unsafe config value for ${key}"
        continue
        ;;
    esac

    # Strip matching single or double quotes around literal values only
    case "$val" in
      \"*\")
        val="${val#\"}"
        val="${val%\"}"
        ;;
      \'*\')
        val="${val#\'}"
        val="${val%\'}"
        ;;
    esac

    case "$key" in
      TIMEOUT)                  TIMEOUT="$val" ;;
      POLL_INTERVAL)            POLL_INTERVAL="$val" ;;
      REFRESH_REAPPLY_INTERVAL) REFRESH_REAPPLY_INTERVAL="$val" ;;
      HEARTBEAT_INTERVAL)       HEARTBEAT_INTERVAL="$val" ;;
      SCENARIO_B_SCAN_INTERVAL) SCENARIO_B_SCAN_INTERVAL="$val" ;;
      MAX_LOG_SIZE)             MAX_LOG_SIZE="$val" ;;
      REFRESH_RATE)             REFRESH_RATE="$val" ;;
      DISPLAY_WIDTH)            DISPLAY_WIDTH="$val" ;;
      DISPLAY_HEIGHT)           DISPLAY_HEIGHT="$val" ;;
      STOP_USER_TIMEOUT)        STOP_USER_TIMEOUT="$val" ;;
      STOP_VERIFY_TIMEOUT)      STOP_VERIFY_TIMEOUT="$val" ;;
      SWITCH_VERIFY_TIMEOUT)    SWITCH_VERIFY_TIMEOUT="$val" ;;
      BOOT_SETTLE_SECS)         BOOT_SETTLE_SECS="$val" ;;
      ALLOW_STOP_GUEST)         ALLOW_STOP_GUEST="$val" ;;
      DRY_RUN)                  DRY_RUN="$val" ;;
      *)
        log_msg "WARN" "Ignoring unknown config key '${key}'"
        ;;
    esac
  done < "$conf_file"
}

load_config() {
  local conf_file
  conf_file="${1:-${CONFIG_FILE:-${MODDIR:-.}/config.conf}}"

  if [ -f "$conf_file" ] && [ -r "$conf_file" ]; then
    _parse_config_file_safe "$conf_file"
  fi

  _validate_cfg_uint TIMEOUT                  600   30    86400
  _validate_cfg_uint POLL_INTERVAL            5     1     3600
  _validate_cfg_uint REFRESH_REAPPLY_INTERVAL 30    5     86400
  _validate_cfg_uint HEARTBEAT_INTERVAL       600   60    86400
  _validate_cfg_uint SCENARIO_B_SCAN_INTERVAL 30    5     86400
  _validate_cfg_uint MAX_LOG_SIZE             65536 4096  104857600
  _validate_cfg_uint REFRESH_RATE             60    30    240
  _validate_cfg_uint DISPLAY_WIDTH            1600  1     16384
  _validate_cfg_uint DISPLAY_HEIGHT           2560  1     16384
  _validate_cfg_uint STOP_USER_TIMEOUT        20    5     600
  _validate_cfg_uint STOP_VERIFY_TIMEOUT      15    5     600
  _validate_cfg_uint SWITCH_VERIFY_TIMEOUT    15    5     600
  _validate_cfg_uint BOOT_SETTLE_SECS         10    0     600
  _validate_cfg_uint ALLOW_STOP_GUEST         0     0     1
  _validate_cfg_uint DRY_RUN                  0     0     1

  if [ "$_NABU_ENV_DRY_RUN" = "1" ]; then
    DRY_RUN=1
  fi
  return 0
}

# ── Singleton Process Locking ────────────────────────────────────────────────

_is_pid_active() {
  local pid expected_name cmdline
  pid="$1"
  expected_name="${2:-}"

  is_uint "$pid" || return 1
  [ "$pid" -eq "$$" ] && return 1
  kill -0 "$pid" 2>/dev/null || return 1

  if [ -r "/proc/${pid}/cmdline" ]; then
    cmdline=$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)
    [ -z "$cmdline" ] && return 1
    if [ -n "$expected_name" ]; then
      case "$cmdline" in
        *"$expected_name"*) return 0 ;;
        *) return 1 ;;
      esac
    else
      case "$cmdline" in
        *"${0##*/}"*|*sh*|*ash*|*dash*|*mksh*|*bash*|*sleep*) return 0 ;;
        *) return 1 ;;
      esac
    fi
  fi

  return 0
}

_write_pidfile_atomic() {
  local pidfile tmp
  pidfile="$1"
  tmp="${pidfile}.tmp.$$"
  printf '%s\n' "$$" > "$tmp" 2>/dev/null || return 1
  mv -f "$tmp" "$pidfile" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  return 0
}

_flock_fd_works() {
  local probe_dir probe rc
  if [ "$_NABU_FLOCK_FD_CAPABLE" = "1" ]; then
    return 0
  elif [ "$_NABU_FLOCK_FD_CAPABLE" = "0" ]; then
    return 1
  fi

  if ! command -v flock >/dev/null 2>&1; then
    _NABU_FLOCK_FD_CAPABLE=0
    return 1
  fi

  probe_dir="${1:-$RUN_DIR}"
  [ -n "$probe_dir" ] || probe_dir="/tmp"
  mkdir -p "$probe_dir" 2>/dev/null || true
  probe="${probe_dir}/.nabu_flock_probe.$$"

  if eval "exec 7>\"$probe\"" 2>/dev/null; then
    flock -n 7 >/dev/null 2>&1
    rc=$?
    exec 7>&- 2>/dev/null || true
    rm -f "$probe" 2>/dev/null || true
    if [ "$rc" -eq 0 ]; then
      _NABU_FLOCK_FD_CAPABLE=1
      return 0
    fi
  else
    rm -f "$probe" 2>/dev/null || true
  fi

  _NABU_FLOCK_FD_CAPABLE=0
  return 1
}

acquire_singleton_lock() {
  local lockfile pidfile expected_name lock_dir pid_dir probe_dir old_pid reclaim_dir rpid flock_err
  lockfile="${1:-$RUN_DIR/nabu_auto_switch.lock}"
  pidfile="${2:-$RUN_DIR/nabu_auto_switch.pid}"
  expected_name="${3:-}"

  lock_dir="${lockfile%/*}"
  pid_dir="${pidfile%/*}"
  [ "$lock_dir" != "$lockfile" ] && [ -n "$lock_dir" ] && mkdir -p "$lock_dir" 2>/dev/null || true
  [ "$pid_dir" != "$pidfile" ] && [ -n "$pid_dir" ] && mkdir -p "$pid_dir" 2>/dev/null || true

  if [ "$lock_dir" != "$lockfile" ] && [ -n "$lock_dir" ]; then
    probe_dir="$lock_dir"
  else
    probe_dir="$RUN_DIR"
  fi

  if _flock_fd_works "$probe_dir"; then
    eval "exec 9>\"$lockfile\"" 2>/dev/null || return 2
    if ! flock_err=$(flock -n 9 2>&1); then
      exec 9>&- 2>/dev/null || true
      case "$flock_err" in
        *[Bb]ad\ file*|*EBADF*|*[Ii]nvalid*)
          _NABU_FLOCK_FD_CAPABLE=0
          ;;
        *)
          log_msg "INFO" "Another instance is already running (flock held: $lockfile)"
          return 1
          ;;
      esac
    else
      _write_pidfile_atomic "$pidfile" || true
      _NABU_LOCK_FILE="$lockfile"
      _NABU_PID_FILE="$pidfile"
      _NABU_LOCK_MODE="flock"
      return 0
    fi
  fi

  # Fallback when flock is unavailable: atomic O_EXCL lockfile + atomic mkdir reclaim mutex
  if ! ( set -C; printf '%s\n' "$$" > "$lockfile" ) 2>/dev/null; then
    reclaim_dir="${lockfile}.reclaim"
    if ! mkdir "$reclaim_dir" 2>/dev/null; then
      rpid=$(read_sysfs_val "$reclaim_dir/pid" 2>/dev/null || true)
      if [ -n "$rpid" ] && is_uint "$rpid" && ! kill -0 "$rpid" 2>/dev/null; then
        rm -rf "$reclaim_dir" 2>/dev/null || true
        mkdir "$reclaim_dir" 2>/dev/null || {
          log_msg "INFO" "Lock contention during stale recovery ($lockfile)"
          return 1
        }
      else
        log_msg "INFO" "Another instance is acquiring or holding lock ($lockfile)"
        return 1
      fi
    fi
    printf '%s\n' "$$" > "$reclaim_dir/pid" 2>/dev/null || true

    old_pid=""
    if [ -r "$lockfile" ]; then
      old_pid=$(read_sysfs_val "$lockfile" 2>/dev/null || true)
    fi
    if [ -z "$old_pid" ] && [ -r "$pidfile" ]; then
      old_pid=$(read_sysfs_val "$pidfile" 2>/dev/null || true)
    fi

    if [ -n "$old_pid" ] && _is_pid_active "$old_pid" "$expected_name"; then
      rm -rf "$reclaim_dir" 2>/dev/null || true
      log_msg "INFO" "Another instance is already running (pid=$old_pid)"
      return 1
    fi

    # Stale lockfile: unlink and acquire atomically while holding reclaim mutex
    rm -f "$lockfile" 2>/dev/null || true
    if ! ( set -C; printf '%s\n' "$$" > "$lockfile" ) 2>/dev/null; then
      rm -rf "$reclaim_dir" 2>/dev/null || true
      log_msg "INFO" "Lock contention while replacing stale lock ($lockfile)"
      return 1
    fi

    _write_pidfile_atomic "$pidfile" || true
    rm -rf "$reclaim_dir" 2>/dev/null || true
    _NABU_LOCK_FILE="$lockfile"
    _NABU_PID_FILE="$pidfile"
    _NABU_LOCK_MODE="pidfile"
    return 0
  fi

  _write_pidfile_atomic "$pidfile" || true
  _NABU_LOCK_FILE="$lockfile"
  _NABU_PID_FILE="$pidfile"
  _NABU_LOCK_MODE="pidfile"
  return 0
}

release_singleton_lock() {
  local cur_pid
  if [ "$_NABU_LOCK_MODE" = "flock" ]; then
    exec 9>&- 2>/dev/null || true
  fi

  if [ -n "$_NABU_PID_FILE" ] && [ -f "$_NABU_PID_FILE" ]; then
    cur_pid=$(read_sysfs_val "$_NABU_PID_FILE" 2>/dev/null || true)
    if [ "$cur_pid" = "$$" ]; then
      rm -f "$_NABU_PID_FILE" 2>/dev/null || true
    fi
  fi

  if [ "$_NABU_LOCK_MODE" = "pidfile" ] && [ -n "$_NABU_LOCK_FILE" ] && [ -f "$_NABU_LOCK_FILE" ]; then
    cur_pid=$(read_sysfs_val "$_NABU_LOCK_FILE" 2>/dev/null || true)
    if [ "$cur_pid" = "$$" ]; then
      rm -f "$_NABU_LOCK_FILE" 2>/dev/null || true
    fi
  fi

  _NABU_LOCK_FILE=""
  _NABU_PID_FILE=""
  _NABU_LOCK_MODE=""
  return 0
}

close_inherited_lock_fd() {
  exec 9>&- 2>/dev/null || true
}
