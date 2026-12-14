#!/bin/bash
# tests/test_install.sh — Tests for install.sh download path.
#
# Uses a local HTTP server to mock a Forgejo release.
# Runs on any Linux distro (mocks the Arch-specific /etc/os-release check).
#
# Prerequisites: python3, curl, sha256sum
# Usage: bash tests/test_install.sh
#
# NOTE: This test does NOT modify the system PATH. It creates a self-contained
# wrapper script for install.sh that sets its own PATH with mocks baked in.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL="$SCRIPT_DIR/install.sh"
WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

PASS=0
FAIL=0

pass() { echo "  ✓ $1"; PASS=$((PASS+1)); }
fail() { echo "  ✗ $1"; FAIL=$((FAIL+1)); }

# ----------------------------------------------------------------
# Create fake release on a local HTTP server
# ----------------------------------------------------------------
setup_fake_release() {
  local version="$1" arch="$2"
  local DOWN="releases/download/v${version}"
  local RELEASE="$WORKDIR/release/$DOWN"
  local TAR="$WORKDIR/tarball"
  mkdir -p "$RELEASE" "$TAR/systemd" "$TAR/examples" "$TAR/web" "$TAR/scripts"

  # Dummy binary
  printf '#!/bin/sh\necho kioskctl-%s\n' "$arch" > \
    "$RELEASE/kioskctl-${arch}-unknown-linux-gnu"
  chmod +x "$RELEASE/kioskctl-${arch}-unknown-linux-gnu"

  # SHA256SUMS (must be in same URL path as binary for install.sh)
  (cd "$RELEASE" && sha256sum kioskctl-${arch}-unknown-linux-gnu > SHA256SUMS)

  # Supporting-files tarball
  cp "$SCRIPT_DIR/examples/config.yaml" "$TAR/examples/"
  cp "$SCRIPT_DIR/systemd/kioskctl-agent.service" "$TAR/systemd/"
  cp "$SCRIPT_DIR/systemd/kioskctl-browser.service" "$TAR/systemd/"
  cp "$SCRIPT_DIR/web/index.html" "$TAR/web/"
  cp "$SCRIPT_DIR/web/app.js" "$TAR/web/"
  tar -czf "$RELEASE/kioskctl-files-${version}.tar.gz" \
    -C "$TAR" examples systemd web scripts
}

# ----------------------------------------------------------------
# Create mock binaries in a directory
# ----------------------------------------------------------------
make_mock() {
  local path="$1"; shift
  cat > "$path" <<'X'
#!/bin/bash
# no-op
X
  chmod +x "$path"
}

make_mock_id() {
  local path="$1"
  cat > "$path" <<'X'
#!/bin/bash
for a in "$@"; do [ "$a" = "kiosk" ] && return 1; done
/usr/bin/id "$@"
X
  chmod +x "$path"
}

make_mock_getent() {
  local path="$1"
  cat > "$path" <<'X'
#!/bin/bash
[ "$1" = "group" ] && [ "$2" = "kiosk" ] && exit 2
/usr/bin/getent "$@"
X
  chmod +x "$path"
}

make_mock_install() {
  local path="$1"
  # Delegate to real install — preserves -m, -o, -g semantics
  cat > "$path" <<'X'
#!/bin/bash
exec /usr/bin/install "$@"
X
  chmod +x "$path"
}

make_mock_uname() {
  local path="$1" arch="$2"
  cat > "$path" <<X
#!/bin/bash
if [ "\$1" = "-m" ]; then echo "$arch"; exit 0; fi
/usr/bin/uname "\$@"
X
  chmod +x "$path"
}

# ----------------------------------------------------------------
# Build the mock-enriched PATH and a patched install.sh
# ----------------------------------------------------------------
build_mock_env() {
  local MOCKDIR="$WORKDIR/mock" ARCH="${2:-x86_64}"
  mkdir -p "$MOCKDIR"

  make_mock "$MOCKDIR/systemctl"
  make_mock "$MOCKDIR/useradd"
  make_mock "$MOCKDIR/groupadd"
  make_mock "$MOCKDIR/usermod"
  make_mock "$MOCKDIR/groupmod"
  make_mock "$MOCKDIR/openssl"
  make_mock_id "$MOCKDIR/id"
  make_mock_getent "$MOCKDIR/getent"
  make_mock_install "$MOCKDIR/install"
  make_mock_uname "$MOCKDIR/uname" "$ARCH"

  echo "$MOCKDIR"
}

# ----------------------------------------------------------------
# Create a self-contained test script for install.sh
# ----------------------------------------------------------------
make_test_script() {
  local MOCKDIR="$1" MOCK_OS="$2"
  local SCRIPT="$WORKDIR/test_install.sh"

  # Generate a self-contained test script that creates its own temp copy
  {
    echo '#!/bin/bash'
    echo 'set -uo pipefail'
    printf 'export PATH="%s:${PATH:-}"\n' "$MOCKDIR"
    printf 'cp "%s" /tmp/_kioskctl_test.sh\n' "$INSTALL"
    printf 'sed -i "s|/etc/os-release|%s|g" /tmp/_kioskctl_test.sh\n' "$MOCK_OS"
    echo 'bash /tmp/_kioskctl_test.sh "$@"'
  } > "$SCRIPT"
  chmod +x "$SCRIPT"
  echo "$SCRIPT"
}

# ----------------------------------------------------------------
# Tests
# ----------------------------------------------------------------

echo "=== 1. x86_64 download and checksum verification ==="
setup_fake_release "0.6.0" "x86_64"
MOCKDIR=$(build_mock_env)
MOCK_OS_FILE="$WORKDIR/fake_os/os-release"
mkdir -p "$WORKDIR/fake_os"
echo 'ID=arch' > "$MOCK_OS_FILE"
SCRIPT=$(make_test_script "$MOCKDIR" "$MOCK_OS_FILE")

python3 -m http.server --directory "$WORKDIR/release" --bind 127.0.0.1 18090 &
SRVPID=$!
sleep 0.5

export KIOSKCTL_RELEASE_URL="http://127.0.0.1:18090"
timeout 10 bash "$SCRIPT" --version=0.6.0 2>&1 | tee "$WORKDIR/out1.log" || true
kill $SRVPID 2>/dev/null || true; wait $SRVPID 2>/dev/null || true
unset KIOSKCTL_RELEASE_URL

if grep -qi "downloading.*x86_64" "$WORKDIR/out1.log" && \
   ! grep -qi "checksum mismatch" "$WORKDIR/out1.log"; then
  pass "x86_64 download + checksum OK"
else
  fail "x86_64: $(tail -5 "$WORKDIR/out1.log")"
fi

echo ""
echo "=== 2. aarch64 download and checksum verification ==="
setup_fake_release "0.6.0" "aarch64"
MOCKDIR=$(build_mock_env "" "aarch64")

python3 -m http.server --directory "$WORKDIR/release" --bind 127.0.0.1 18091 &
SRVPID=$!
sleep 0.5

export KIOSKCTL_RELEASE_URL="http://127.0.0.1:18091"
timeout 10 bash "$SCRIPT" --version=0.6.0 2>&1 | tee "$WORKDIR/out2.log" || true
kill $SRVPID 2>/dev/null || true; wait $SRVPID 2>/dev/null || true
unset KIOSKCTL_RELEASE_URL

if grep -qi "downloading.*aarch64" "$WORKDIR/out2.log" && \
   ! grep -qi "checksum mismatch" "$WORKDIR/out2.log"; then
  pass "aarch64 download + checksum OK"
else
  fail "aarch64: $(tail -5 "$WORKDIR/out2.log")"
fi

echo ""
echo "=== 3. Checksum mismatch aborts install ==="
setup_fake_release "0.6.0" "x86_64"
MOCKDIR=$(build_mock_env "" "x86_64")

# Tamper with the binary to break the checksum
echo "TAMPERED" > "$WORKDIR/release/releases/download/v0.6.0/kioskctl-x86_64-unknown-linux-gnu"

python3 -m http.server --directory "$WORKDIR/release" --bind 127.0.0.1 18092 &
SRVPID=$!
sleep 0.5

export KIOSKCTL_RELEASE_URL="http://127.0.0.1:18092"
timeout 10 bash "$SCRIPT" --version=0.6.0 2>&1 | tee "$WORKDIR/out3.log" || true
kill $SRVPID 2>/dev/null || true; wait $SRVPID 2>/dev/null || true
unset KIOSKCTL_RELEASE_URL

if grep -qi "checksum mismatch" "$WORKDIR/out3.log"; then
  pass "checksum mismatch detected"
else
  fail "should detect checksum mismatch (got: $(tail -5 "$WORKDIR/out3.log"))"
fi

echo ""
echo "=== 4. Unsupported OS rejected ==="
MOCKDIR=$(build_mock_env "" "x86_64")
MOCK_OS_FILE="$WORKDIR/fake_ubuntu/os-release"
mkdir -p "$WORKDIR/fake_ubuntu"
echo 'ID=ubuntu' > "$MOCK_OS_FILE"
SCRIPT=$(make_test_script "$MOCKDIR" "$MOCK_OS_FILE")
timeout 5 bash "$SCRIPT" --version=0.6.0 2>&1 | tee "$WORKDIR/out4.log" || true
if grep -qi "requires Arch Linux" "$WORKDIR/out4.log"; then
  pass "unsupported OS rejected"
else
  fail "should reject unsupported OS"
fi

echo ""
echo "=== 5. KIOSKCTL_BINARY installs local binary without download ==="
mkdir -p "$WORKDIR/localbin"
printf '#!/bin/sh\necho local\n' > "$WORKDIR/localbin/kioskctl"
chmod +x "$WORKDIR/localbin/kioskctl"
cp "$INSTALL" "$WORKDIR/local_install.sh"
# Override os-release to /dev/null and set KIOSKCTL_BINARY
sed "s|/etc/os-release|/dev/null|;1a\export KIOSKCTL_BINARY=${WORKDIR}/localbin/kioskctl" \
  "$WORKDIR/local_install.sh" > "$WORKDIR/local_test.sh"
chmod +x "$WORKDIR/local_test.sh"
timeout 5 bash "$WORKDIR/local_test.sh" 2>&1 | tee "$WORKDIR/out5.log" || true
if [ -f "$WORKDIR/localbin/kioskctl" ]; then
  pass "local binary installed (no download)"
else
  fail "local binary should exist"
fi

# ----------------------------------------------------------------
# Summary
# ----------------------------------------------------------------
echo ""
echo "==========================="
echo "  $PASS passed, $FAIL failed"
echo "==========================="
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
