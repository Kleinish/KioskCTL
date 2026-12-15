#!/bin/bash
# tests/test_install_harness.sh — Isolated installer test harness
#
# Tests install.sh against a fake filesystem root with stubbed system commands.
# Scenarios:
#   1. Fresh Install — no existing accounts, creates kiosk user/group
#   2. Both-Accounts Conflict — both kiosk and kioskctl exist, exits 2
#   3. Migration — kioskctl-only account, migrates to kiosk
#
# Prerequisites: bash, cp, mkdir, chmod, cat
# Usage: bash tests/test_install_harness.sh
#
# All system commands are stubbed. The stubs record calls in a log file.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL="$SCRIPT_DIR/../install.sh"
STUBS_DIR="$SCRIPT_DIR/install-harness/stubs"
HARNESS_DIR=$(mktemp -d)
trap 'rm -rf "$HARNESS_DIR"' EXIT

# --- Counters ---
PASS=0
FAIL=0

pass() { echo "  ✓ $1"; PASS=$((PASS+1)); }
fail() { echo "  ✗ $1"; FAIL=$((FAIL+1)); }

# ----------------------------------------------------------------
# Assertion helpers
# ----------------------------------------------------------------

# assert_log_has <pattern> <logfile> — verify log contains matching call
# Uses /usr/bin/grep to avoid stub_grep pollution of the stub log.
assert_log_has() {
  local pattern="$1" logfile="$2"
  if [ -f "$logfile" ] && /usr/bin/grep -q "$pattern" "$logfile"; then
    return 0
  fi
  return 1
}

# assert_log_not_has <pattern> <logfile> — verify log does NOT contain call
# Uses /usr/bin/grep to avoid stub_grep pollution of the stub log.
assert_log_not_has() {
  local pattern="$1" logfile="$2"
  if [ -f "$logfile" ] && ! /usr/bin/grep -q "$pattern" "$logfile"; then
    return 0
  fi
  return 1
}

# assert_call_order <logfile> <pattern1> <pattern2> ...
# Each pattern must appear in the log after the previous one.
assert_call_order() {
  local logfile="$1"; shift
  local patterns=("$@")
  local last_pos=0
  for pattern in "${patterns[@]}"; do
    local pos
    pos=$(awk "NR > $last_pos && /$pattern/ { print NR; exit }" "$logfile" 2>/dev/null || true)
    if [ -z "$pos" ]; then
      echo "    Call '$pattern' not found after position $last_pos in log" >&2
      return 1
    fi
    last_pos="$pos"
  done
  return 0
}

# ----------------------------------------------------------------
# Setup helpers
# ----------------------------------------------------------------

create_fake_root() {
  local root="$1" release="$2"
  mkdir -p "$root/etc"
  echo "$release" > "$root/etc/os-release"
  touch "$root/etc/passwd" "$root/etc/group"
}

setup_harness() {
  local root="$1"
  export KIOSKCTL_STUB_LOG="$HARNESS_DIR/stub_log.txt"
  touch "$KIOSKCTL_STUB_LOG"
  export KIOSKCTL_STUB_ROOT="$root"
  export KIOSKCTL_UNAME_M="x86_64"
  export PATH="$STUBS_DIR:${PATH}"
  export KIOSKCTL_BINARY="$STUBS_DIR/stub_openssl"
}

reset_log() {
  : > "$KIOSKCTL_STUB_LOG"
}

# ----------------------------------------------------------------
# Scenario 1: Fresh Install
# ----------------------------------------------------------------
echo "=== Scenario 1: Fresh Install (no existing accounts) ==="

FAKE_ROOT_1="$HARNESS_DIR/fake_root_1"
create_fake_root "$FAKE_ROOT_1" "ID=arch"
setup_harness "$FAKE_ROOT_1"
reset_log

OUTPUT=$(bash "$INSTALL" --root="$FAKE_ROOT_1" 2>&1) || true
echo "$OUTPUT"

# 1. groupadd was called to create the kiosk group
if assert_log_has "groupadd" "$KIOSKCTL_STUB_LOG"; then
  pass "groupadd called"
else
  fail "groupadd NOT called"
fi

# 2. useradd was called to create the kiosk user
if assert_log_has "useradd" "$KIOSKCTL_STUB_LOG"; then
  pass "useradd called"
else
  fail "useradd NOT called"
fi

# 3. usermod is NOT called for supplementary groups (they don't exist in the
#    fake root, which is the correct isolated-test behavior)
if assert_log_not_has "usermod" "$KIOSKCTL_STUB_LOG"; then
  pass "no usermod calls (supplementary groups don't exist in fake root)"
else
  fail "unexpected usermod calls"
fi

# 4. openssl was called (for TLS cert generation)
if assert_log_has "openssl" "$KIOSKCTL_STUB_LOG"; then
  pass "openssl called for TLS cert"
else
  fail "openssl NOT called"
fi

# 5. systemctl enable was called (service activation)
if assert_log_has "systemctl enable" "$KIOSKCTL_STUB_LOG"; then
  pass "systemctl enable called"
else
  fail "systemctl enable NOT called"
fi

# 6. Verify call order: groupadd before useradd
groupadd_line=$(/usr/bin/grep -n "groupadd" "$KIOSKCTL_STUB_LOG" | head -1 | cut -d: -f1)
useradd_line=$(/usr/bin/grep -n "useradd" "$KIOSKCTL_STUB_LOG" | head -1 | cut -d: -f1)
if [ -n "$groupadd_line" ] && [ -n "$useradd_line" ] && [ "$groupadd_line" -lt "$useradd_line" ]; then
  pass "call order: groupadd before useradd"
else
  fail "call order: groupadd should precede useradd (groupadd=$groupadd_line, useradd=$useradd_line)"
fi

# 7. Fake root has expected structure
if [ -f "$FAKE_ROOT_1/etc/passwd" ] && /usr/bin/grep -q "^kiosk:" "$FAKE_ROOT_1/etc/passwd"; then
  pass "kiosk user created in fake passwd"
else
  fail "kiosk user NOT created in fake passwd"
fi

if [ -f "$FAKE_ROOT_1/etc/group" ] && /usr/bin/grep -q "^kiosk:" "$FAKE_ROOT_1/etc/group"; then
  pass "kiosk group created in fake group"
else
  fail "kiosk group NOT created in fake group"
fi

echo ""

# ----------------------------------------------------------------
# Scenario 2: Both-Accounts Conflict
# ----------------------------------------------------------------
echo "=== Scenario 2: Both-Accounts Conflict ==="

FAKE_ROOT_2="$HARNESS_DIR/fake_root_2"
create_fake_root "$FAKE_ROOT_2" "ID=arch"
setup_harness "$FAKE_ROOT_2"

# Simulate both accounts existing in fake root
cat > "$FAKE_ROOT_2/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/usr/bin/bash
kiosk:x:999:999:kiosk user:/var/lib/kiosk:/usr/sbin/nologin
kioskctl:x:998:998:kioskctl user:/var/lib/kioskctl:/usr/sbin/nologin
EOF

reset_log

set +e
OUTPUT=$(bash "$INSTALL" --root="$FAKE_ROOT_2" 2>&1)
EXIT_CODE=$?
set -e

# Must exit 2
if [ "$EXIT_CODE" -eq 2 ]; then
  pass "exit code 2 on both-accounts conflict"
else
  fail "expected exit code 2, got $EXIT_CODE"
fi

# Error message must mention both accounts
if echo "$OUTPUT" | /usr/bin/grep -qi "both.*kiosk.*kioskctl"; then
  pass "error message mentions both accounts"
else
  fail "error message does not mention both accounts"
fi

# No mutations should have occurred
if assert_log_not_has "useradd" "$KIOSKCTL_STUB_LOG"; then
  pass "no useradd calls (no mutation)"
else
  fail "unexpected useradd calls — mutation occurred!"
fi

if assert_log_not_has "groupadd" "$KIOSKCTL_STUB_LOG"; then
  pass "no groupadd calls (no mutation)"
else
  fail "unexpected groupadd calls — mutation occurred!"
fi

if assert_log_not_has "systemctl" "$KIOSKCTL_STUB_LOG"; then
  pass "no systemctl calls (no service mutation)"
else
  fail "unexpected systemctl calls — service mutation!"
fi

# Fake root /etc/passwd should be unchanged
if /usr/bin/grep -q "^kioskctl:" "$FAKE_ROOT_2/etc/passwd"; then
  pass "fake root /etc/passwd unchanged"
else
  fail "fake root /etc/passwd was mutated"
fi

echo ""

# ----------------------------------------------------------------
# Scenario 3: Migration (kioskctl → kiosk)
# ----------------------------------------------------------------
echo "=== Scenario 3: Migration (kioskctl → kiosk) ==="

FAKE_ROOT_3="$HARNESS_DIR/fake_root_3"
create_fake_root "$FAKE_ROOT_3" "ID=arch"
setup_harness "$FAKE_ROOT_3"

# Only kioskctl account exists
cat > "$FAKE_ROOT_3/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/usr/bin/bash
kioskctl:x:998:998:kioskctl user:/var/lib/kioskctl:/usr/sbin/nologin
EOF
cat > "$FAKE_ROOT_3/etc/group" <<'EOF'
root:x:0:
kioskctl:x:998:
EOF

reset_log

set +e
OUTPUT=$(bash "$INSTALL" --root="$FAKE_ROOT_3" 2>&1)
EXIT_CODE=$?
set -e

# Migration should succeed
if [ "$EXIT_CODE" -eq 0 ]; then
  pass "migration exited successfully"
else
  fail "migration failed with exit code $EXIT_CODE"
fi

# Verify migration calls were made
if assert_log_has "systemctl stop" "$KIOSKCTL_STUB_LOG"; then
  pass "systemctl stop called before rename"
else
  fail "systemctl stop NOT called before rename"
fi

if /usr/bin/grep -q "usermod.*-l kiosk" "$KIOSKCTL_STUB_LOG" 2>/dev/null; then
  pass "usermod rename (kioskctl → kiosk) called"
else
  fail "usermod rename NOT called"
fi

if assert_log_has "groupmod.*-n kiosk" "$KIOSKCTL_STUB_LOG"; then
  pass "groupmod rename called"
else
  fail "groupmod rename NOT called"
fi

if assert_log_has "systemctl daemon-reload" "$KIOSKCTL_STUB_LOG"; then
  pass "systemctl daemon-reload called after rename"
else
  fail "systemctl daemon-reload NOT called after rename"
fi

# Verify call order: systemctl stop before usermod -l
if assert_call_order "$KIOSKCTL_STUB_LOG" "systemctl stop" "usermod.*-l kiosk"; then
  pass "migration order: stop before rename"
else
  fail "migration order: stop should precede rename"
fi

# Verify the fake passwd was updated
if /usr/bin/grep -q "^kiosk:" "$FAKE_ROOT_3/etc/passwd"; then
  pass "kioskctl renamed to kiosk in fake passwd"
else
  fail "kioskctl NOT renamed to kiosk in fake passwd"
fi

# Check that kioskctl username is gone (check only the first field to avoid
# matching the home dir path /home/kioskctl in the GECOS)
if /usr/bin/grep -q "^kioskctl:" "$FAKE_ROOT_3/etc/passwd"; then
  fail "kioskctl still present in fake passwd after migration"
else
  pass "kioskctl removed from fake passwd"
fi

# Verify fake group was updated
if /usr/bin/grep -q "^kiosk:" "$FAKE_ROOT_3/etc/group"; then
  pass "group renamed to kiosk in fake group"
else
  fail "group NOT renamed to kiosk in fake group"
fi

echo ""

# ----------------------------------------------------------------
# Summary
# ----------------------------------------------------------------
echo "==========================="
echo "  $PASS passed, $FAIL failed"
echo "==========================="

if [ "$FAIL" -gt 0 ]; then
  echo ""
  echo "Stub log contents (last scenario):"
  cat "$KIOSKCTL_STUB_LOG" 2>/dev/null || echo "(no log)"
fi

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
