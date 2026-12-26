#!/system/bin/sh
# Lite-Nabu v2.3.0 — Dynamic Family Link profile_owner.xml Fix (post-fs-data)
# Strict POSIX sh / Android mksh compatible (zero bashisms, zero hardcoded user IDs).

_SELF_DIR="${0%/*}"
[ "$_SELF_DIR" = "$0" ] && _SELF_DIR="."
if [ -n "${MODDIR:-}" ]; then
  MODDIR=$(CDPATH= cd -- "$MODDIR" 2>/dev/null && pwd || printf '%s' "$MODDIR")
else
  MODDIR=$(CDPATH= cd -- "$_SELF_DIR" 2>/dev/null && pwd || printf '%s' "$_SELF_DIR")
fi

: "${LOG_FILE:=$MODDIR/post-fs-data.log}"
: "${SYSTEM_USERS_DIR:=/data/system/users}"
: "${TMP_DIR:=/data/local/tmp}"

if [ -z "${ABX2XML_BIN:-}" ]; then
  ABX2XML_BIN=$(command -v abx2xml 2>/dev/null || echo "/system/bin/abx2xml")
fi
if [ -z "${XML2ABX_BIN:-}" ]; then
  XML2ABX_BIN=$(command -v xml2abx 2>/dev/null || echo "/system/bin/xml2abx")
fi

if [ -r "$MODDIR/lib/common.sh" ]; then
  . "$MODDIR/lib/common.sh"
else
  is_uint() {
    case "${1:-}" in
      ""|*[!0-9]*) return 1 ;;
      *) return 0 ;;
    esac
  }
  log_msg() {
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${1:-INFO}" "${2:-}" >> "$LOG_FILE" 2>/dev/null || true
  }
fi

_ACTIVE_TMP_FILES=""
cleanup_tmp_files() {
  local f
  for f in $_ACTIVE_TMP_FILES; do
    [ -n "$f" ] && rm -f "$f" 2>/dev/null || true
  done
  _ACTIVE_TMP_FILES=""
}
trap cleanup_tmp_files EXIT INT TERM

if [ ! -d "$SYSTEM_USERS_DIR" ]; then
  exit 0
fi

for po_file in "$SYSTEM_USERS_DIR"/*/profile_owner.xml; do
  [ -f "$po_file" ] || continue

  user_dir="${po_file%/*}"
  uid="${user_dir##*/}"

  # Skip non-numeric user directories and primary user 0
  if ! is_uint "$uid" || [ "$uid" -eq 0 ]; then
    continue
  fi

  if [ ! -x "$ABX2XML_BIN" ] || [ ! -x "$XML2ABX_BIN" ]; then
    log_msg "ERROR" "Missing abx2xml (${ABX2XML_BIN}) or xml2abx (${XML2ABX_BIN}) — cannot process ${po_file}"
    exit 1
  fi

  mkdir -p "$TMP_DIR" 2>/dev/null || true

  tmp_xml="${TMP_DIR}/po_${uid}.$$.xml"
  tmp_patched="${TMP_DIR}/po_${uid}.$$.patched.xml"
  tmp_abx="${TMP_DIR}/po_${uid}.$$.abx"
  tmp_verify="${TMP_DIR}/po_${uid}.$$.verify.xml"
  _ACTIVE_TMP_FILES="$tmp_xml $tmp_patched $tmp_abx $tmp_verify"

  if ! "$ABX2XML_BIN" "$po_file" "$tmp_xml" 2>/dev/null; then
    log_msg "ERROR" "Failed to convert ${po_file} to XML via ${ABX2XML_BIN}"
    cleanup_tmp_files
    continue
  fi

  # Verify <profile-owner contains Family Link supervision package before mutating
  if ! grep -q '<profile-owner' "$tmp_xml" 2>/dev/null || \
     ! grep -q 'com\.google\.android\.gms\.supervision' "$tmp_xml" 2>/dev/null; then
    log_msg "INFO" "Skipping user ${uid} profile_owner.xml (non-supervision profile owner)"
    cleanup_tmp_files
    continue
  fi

  # Idempotency check (handles both double-quoted and single-quoted attributes)
  if grep -q 'isPoOrganizationOwnedDevice="true"' "$tmp_xml" 2>/dev/null || \
     grep -q "isPoOrganizationOwnedDevice='true'" "$tmp_xml" 2>/dev/null; then
    log_msg "INFO" "User ${uid} profile_owner.xml already has isPoOrganizationOwnedDevice=true"
    cleanup_tmp_files
    continue
  fi

  # Create .orig backup only if it does not already exist
  if [ ! -f "${po_file}.orig" ]; then
    cp -p "$po_file" "${po_file}.orig" 2>/dev/null || cp "$po_file" "${po_file}.orig" 2>/dev/null || true
  fi

  if ! awk '
    BEGIN { in_po = 0; patched = 0 }
    {
      line = $0
      prefix = ""
      if (!in_po) {
        if (match(line, /<profile-owner([ \t\r]|\/?>|$)/)) {
          prefix = substr(line, 1, RSTART - 1)
          line = substr(line, RSTART)
          in_po = 1
        }
      }
      if (in_po) {
        if (line ~ /isPoOrganizationOwnedDevice[ \t]*=[ \t]*("[^"]*"|'\''[^'\'']*'\'')/) {
          gsub(/isPoOrganizationOwnedDevice[ \t]*=[ \t]*"[^"]*"/, "isPoOrganizationOwnedDevice=\"true\"", line)
          gsub(/isPoOrganizationOwnedDevice[ \t]*=[ \t]*'\''[^'\'']*'\''/, "isPoOrganizationOwnedDevice=\"true\"", line)
          patched = 1
        }
        if (!patched && line ~ />/) {
          if (line ~ /\/>/) {
            sub(/[ \t]*\/>/, " isPoOrganizationOwnedDevice=\"true\" />", line)
          } else {
            sub(/[ \t]*>/, " isPoOrganizationOwnedDevice=\"true\">", line)
          }
          patched = 1
        }
        if (line ~ />/) {
          in_po = 0
        }
      }
      print prefix line
    }
  ' "$tmp_xml" > "$tmp_patched"; then
    log_msg "ERROR" "Failed to patch XML for user ${uid}; original file untouched"
    cleanup_tmp_files
    continue
  fi

  if ! "$XML2ABX_BIN" "$tmp_patched" "$tmp_abx" 2>/dev/null; then
    log_msg "ERROR" "Failed to convert modified XML back to ABX for user ${uid}; original file untouched"
    cleanup_tmp_files
    continue
  fi

  # Round-trip verification before overwriting live ABX
  if ! "$ABX2XML_BIN" "$tmp_abx" "$tmp_verify" 2>/dev/null || \
     ! grep -q '<profile-owner' "$tmp_verify" 2>/dev/null || \
     { ! grep -q 'isPoOrganizationOwnedDevice="true"' "$tmp_verify" 2>/dev/null && \
       ! grep -q "isPoOrganizationOwnedDevice='true'" "$tmp_verify" 2>/dev/null; } || \
     ! grep -q 'com\.google\.android\.gms\.supervision' "$tmp_verify" 2>/dev/null; then
    log_msg "ERROR" "ABX round-trip verification failed for user ${uid}; original file untouched"
    cleanup_tmp_files
    continue
  fi

  if cp "$tmp_abx" "$po_file" 2>/dev/null; then
    chmod 0600 "$po_file" 2>/dev/null || true
    chown 1000:1000 "$po_file" 2>/dev/null || chown system:system "$po_file" 2>/dev/null || true
    chcon u:object_r:system_data_file:s0 "$po_file" 2>/dev/null || true
    log_msg "INFO" "Patched ${po_file} with isPoOrganizationOwnedDevice=\"true\" (backup: ${po_file}.orig)"
  else
    log_msg "ERROR" "Failed to write verified ABX to ${po_file}"
  fi

  cleanup_tmp_files
done

exit 0
