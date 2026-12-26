#!/bin/sh
# Mock tests for post-fs-data.sh dynamic Family Link profile_owner.xml patching.

TEST_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$TEST_DIR/mocks/test_helpers.sh"

POST_FS="$REPO_ROOT/post-fs-data.sh"
if [ ! -f "$POST_FS" ]; then
  printf 'FAIL: %s not found\n' "$POST_FS" >&2
  exit 1
fi

setup_post_fs_sandbox() {
  setup_sandbox
  MODDIR="$TEST_SANDBOX/mod"
  mkdir -p "$MODDIR"
  cp "$POST_FS" "$MODDIR/post-fs-data.sh"
  [ -d "$REPO_ROOT/lib" ] && cp -r "$REPO_ROOT/lib" "$MODDIR/"

  export SYSTEM_USERS_DIR="$TEST_SANDBOX/data/system/users"
  export TMP_DIR="$RUN_DIR"
  export ABX2XML_BIN="$(command -v abx2xml)"
  export XML2ABX_BIN="$(command -v xml2abx)"
  mkdir -p "$SYSTEM_USERS_DIR/0" "$SYSTEM_USERS_DIR/10" "$SYSTEM_USERS_DIR/12" "$SYSTEM_USERS_DIR/15"
}

# ── Test 1: Dynamic User 10 ("false"->"true"), User 15 (absent->"true"), User 0 & non-supervision skip ─
begin_test "post-fs-data: dynamic UIDs patched, User 0 & non-supervision untouched"
setup_post_fs_sandbox

# User 0: must never be touched even if file exists
cat > "$SYSTEM_USERS_DIR/0/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner component="com.google.android.gms.supervision/Receiver" />
EOF

# User 10: isPoOrganizationOwnedDevice="false" -> "true"
cat > "$SYSTEM_USERS_DIR/10/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner package="com.google.android.gms.supervision" isPoOrganizationOwnedDevice="false" />
EOF

# User 15: absent attribute -> inject isPoOrganizationOwnedDevice="true"
cat > "$SYSTEM_USERS_DIR/15/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner component="com.google.android.gms.supervision/com.google.android.gms.kids.account.receiver.ProfileOwnerReceiver" />
EOF

# User 12: non-supervision profile owner -> skip
cat > "$SYSTEM_USERS_DIR/12/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner package="com.example.workmdm" isPoOrganizationOwnedDevice="false" />
EOF

sh "$MODDIR/post-fs-data.sh"
rc=$?

if assert_eq "$rc" "0" "post-fs-data.sh should exit 0" && \
   assert_file_not_contains "$SYSTEM_USERS_DIR/0/profile_owner.xml" "isPoOrganizationOwnedDevice" "User 0 must be ignored" && \
   assert_file_exists "$SYSTEM_USERS_DIR/10/profile_owner.xml.orig" "User 10 .orig backup must exist" && \
   assert_file_contains "$SYSTEM_USERS_DIR/10/profile_owner.xml" 'isPoOrganizationOwnedDevice="true"' "User 10 false->true" && \
   assert_file_not_contains "$SYSTEM_USERS_DIR/10/profile_owner.xml" 'isPoOrganizationOwnedDevice="false"' "User 10 false removed" && \
   assert_file_exists "$SYSTEM_USERS_DIR/15/profile_owner.xml.orig" "User 15 .orig backup must exist" && \
   assert_file_contains "$SYSTEM_USERS_DIR/15/profile_owner.xml" 'isPoOrganizationOwnedDevice="true"' "User 15 absent->true" && \
   assert_file_contains "$SYSTEM_USERS_DIR/12/profile_owner.xml" 'isPoOrganizationOwnedDevice="false"' "non-supervision User 12 untouched"; then
  if [ ! -f "$SYSTEM_USERS_DIR/12/profile_owner.xml.orig" ]; then
    pass_test
  else
    fail_test "non-supervision User 12 should not create .orig backup"
  fi
fi
teardown_sandbox

# ── Test 2: Idempotency on repeat runs ────────────────────────────
begin_test "post-fs-data: idempotent on repeat runs & preserves .orig"
setup_post_fs_sandbox
cat > "$SYSTEM_USERS_DIR/10/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner component="com.google.android.gms.supervision/Receiver" />
EOF
sh "$MODDIR/post-fs-data.sh"
orig_snap=$(cat "$SYSTEM_USERS_DIR/10/profile_owner.xml.orig")
sh "$MODDIR/post-fs-data.sh"
rc2=$?
orig_after=$(cat "$SYSTEM_USERS_DIR/10/profile_owner.xml.orig")
cnt_attr=$(grep -o 'isPoOrganizationOwnedDevice="true"' "$SYSTEM_USERS_DIR/10/profile_owner.xml" | wc -l | tr -d ' ')

if assert_eq "$rc2" "0" "second run should exit 0" && \
   assert_eq "$orig_after" "$orig_snap" ".orig backup must not be overwritten" && \
   assert_eq "$cnt_attr" "1" "attribute must appear exactly once"; then
  pass_test
fi
teardown_sandbox

# ── Test 3: Corrupt round-trip abx2xml verification leaves original intact ─
begin_test "post-fs-data: failed round-trip leaves profile_owner.xml untouched"
setup_post_fs_sandbox
cat > "$SYSTEM_USERS_DIR/10/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner component="com.google.android.gms.supervision/Receiver" />
EOF
before=$(cat "$SYSTEM_USERS_DIR/10/profile_owner.xml")
export MOCK_XML2ABX_CORRUPT=1
sh "$MODDIR/post-fs-data.sh"
unset MOCK_XML2ABX_CORRUPT
after=$(cat "$SYSTEM_USERS_DIR/10/profile_owner.xml")

if assert_eq "$after" "$before" "failed round-trip must leave profile_owner.xml untouched"; then
  pass_test
fi
teardown_sandbox

# ── Test 4: Multi-line <profile-owner> & single-quoted attrs ──────
begin_test "post-fs-data: multi-line <profile-owner> & single-quoted attrs"
setup_post_fs_sandbox
cat > "$SYSTEM_USERS_DIR/10/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner
  package="com.google.android.gms.supervision"
  component="com.google.android.gms.supervision/Receiver" />
EOF
cat > "$SYSTEM_USERS_DIR/15/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner package='com.google.android.gms.supervision' isPoOrganizationOwnedDevice='false' />
EOF
cat > "$SYSTEM_USERS_DIR/12/profile_owner.xml" <<'EOF'
<!-- MOCK_ABX -->
<profile-owner package='com.google.android.gms.supervision' isPoOrganizationOwnedDevice='true' />
EOF
sh "$MODDIR/post-fs-data.sh"
rc4=$?
if assert_eq "$rc4" "0" "post-fs-data.sh must exit 0" && \
   assert_file_contains "$SYSTEM_USERS_DIR/10/profile_owner.xml" 'isPoOrganizationOwnedDevice="true"' "multi-line XML must be patched" && \
   assert_file_contains "$SYSTEM_USERS_DIR/15/profile_owner.xml" "isPoOrganizationOwnedDevice=" "single-quoted false must be patched" && \
   assert_file_not_contains "$SYSTEM_USERS_DIR/15/profile_owner.xml" "isPoOrganizationOwnedDevice='false'" "single-quoted false must be replaced" && \
   [ ! -f "$SYSTEM_USERS_DIR/12/profile_owner.xml.orig" ]; then
  pass_test
elif [ "$rc4" -eq 0 ] && [ -f "$SYSTEM_USERS_DIR/12/profile_owner.xml.orig" ]; then
  fail_test "single-quoted 'true' already present must be idempotent without creating .orig"
fi
teardown_sandbox

report_results "test_post_fs_data"
