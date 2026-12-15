#!/bin/bash
# /opt/kioskctl/install.sh — installer for KioskCTL
# Download and install a prebuilt binary from the latest Forgejo release,
# or install a local binary when KIOSKCTL_BINARY is set.
set -euo pipefail

# --- Version ---
# Usage:  sudo ./install.sh --version=TAG   (default: latest release)
# --root PREFIX  test-only: prefix all system paths with PREFIX
VERSION="latest"
ROOT=""
for arg in "$@"; do
  case "$arg" in
    --version=*|--version ) VERSION="${arg#*=}" ;;
    --root=* )            ROOT="${arg#*=}" ;;
    *v[0-9]* )            VERSION="$arg" ;;
  esac
done
[ "$VERSION" = "latest" ] || VERSION="${VERSION#v}"

# --- Test-only root prefix ---
# When --root is set, all paths below are prefixed with ROOT.
# This is a test harness feature only — not a user-facing option.
if [ -n "$ROOT" ]; then
  # Override the os-release path so the OS check reads from the fake root.
  OS_RELEASE="${ROOT}/etc/os-release"
else
  OS_RELEASE="/etc/os-release"
fi

# --- Override ---
TARGET=${KIOSKCTL_TARGET:-/opt/kioskctl}
RELEASE_DIR="$TARGET/.kioskctl-release"
ARCHIVE_DIR="$RELEASE_DIR/files"

if [ -n "${KIOSKCTL_BINARY:-}" ]; then
  # Local-binary mode — no download, no tarball.
  # The caller is responsible for providing config, systemd units, and web assets.
  BIN="$KIOSKCTL_BINARY"
else
  # Release-download mode.

  # --- OS check ---
  if ! grep -q '^ID=arch' "$OS_RELEASE" 2>/dev/null; then
    echo "Error: kioskctl requires Arch Linux (ID=arch in /etc/os-release)" >&2
    exit 1
  fi

  # --- Architecture detection ---
  case "$(uname -m)" in
    x86_64)  ARCH="x86_64" ;;
    aarch64) ARCH="aarch64" ;;
    *)       echo "Error: unsupported architecture '$(uname -m)'. kioskctl supports x86_64 and aarch64." >&2; exit 1 ;;
  esac

  # --- Download URLs ---
  # KIOSKCTL_RELEASE_URL overrides the base URL (for testing).
  REPO="${KIOSKCTL_RELEASE_URL:-https://forgejo.nimbus.website/capsule-corp/KioskCTL}"
  BIN_URL="${REPO}/releases/download/v${VERSION}/kioskctl-${ARCH}-unknown-linux-gnu"
  ARCHIVE_URL="${REPO}/releases/expand_assets/v${VERSION}/kioskctl-files-v${VERSION}.tar.gz"
  BIN_NAME="kioskctl-${ARCH}-unknown-linux-gnu"
  CHECKSUMS_URL="${REPO}/releases/download/v${VERSION}/SHA256SUMS"

  # --- Download binary ---
  echo "Downloading kioskctl v${VERSION} for ${ARCH}…"
  if ! curl -fsSLo "/tmp/${BIN_NAME}" "$BIN_URL"; then
    echo "Error: failed to download binary from $BIN_URL" >&2
    exit 1
  fi

  # --- Verify checksum ---
  echo "Verifying checksum…"
  TMP_SUMS=$(mktemp)
  if curl -fsSLo "$TMP_SUMS" "$CHECKSUMS_URL"; then
    if ! grep -q "$BIN_NAME" "$TMP_SUMS" || \
       ! (cd /tmp && sha256sum -c "$TMP_SUMS" 2>/dev/null) | grep -q "$BIN_NAME: OK"; then
      echo "Error: SHA256 checksum mismatch for $BIN_NAME" >&2
      rm -f "/tmp/${BIN_NAME}" "$TMP_SUMS"
      exit 1
    fi
    rm -f "$TMP_SUMS"
  else
    echo "Error: failed to download SHA256SUMS — aborting install." >&2
    rm -f "/tmp/${BIN_NAME}"
    exit 1
  fi

  # --- Download supporting-files tarball ---
  if curl -fsSLo /tmp/kioskctl-files.tar.gz "$ARCHIVE_URL" 2>/dev/null; then
    echo "Downloading supporting files …"
    mkdir -p "$ARCHIVE_DIR"
    tar -xzf /tmp/kioskctl-files.tar.gz -C "$ARCHIVE_DIR"
    rm -f /tmp/kioskctl-files.tar.gz
  fi

  BIN="/tmp/${BIN_NAME}"
fi

# --- User / group ---
STAMP="$(date +%Y%m%d-%H%M%S)"

# Helper: prefix a path with ROOT when set
prefix_root() {
  if [ -n "$ROOT" ]; then
    echo "${ROOT}${1}"
  else
    echo "$1"
  fi
}

# Paths used by the user/group section
ETC_KIOSKCTL=$(prefix_root "/etc/kioskctl")
VAR_LIB_KIOSK=$(prefix_root "/var/lib/kiosk")
VAR_LIB_KIOSKCTL=$(prefix_root "/var/lib/kioskctl")
RUN_KIOSKCTL=$(prefix_root "/run/kioskctl")
USR_LOCAL_BIN=$(prefix_root "/usr/local/bin")
USR_SBIN_NOLOGIN=$(prefix_root "/usr/sbin/nologin")
ETC_SYSTEMD=$(prefix_root "/etc/systemd/system")

# Check whether a kiosk user already exists before creating or migrating
if id kiosk >/dev/null 2>&1; then
  # kiosk account exists — verify it is not a migration conflict
  if id kioskctl >/dev/null 2>&1; then
    echo "Error: both 'kiosk' and 'kioskctl' system accounts exist." >&2
    echo "The installer cannot decide which account to use. Please remove" >&2
    echo "one of them manually before re-running the installer." >&2
    exit 2
  fi
  echo "Account 'kiosk' already exists — skipping creation."
else
  # kiosk does not exist — check for a kioskctl account to migrate
  if id kioskctl >/dev/null 2>&1; then
    echo "Found existing 'kioskctl' account — migrating to 'kiosk'."

    # Stop KioskCTL units before renaming (spec requirement)
    echo "Stopping KioskCTL units before migration…"
    systemctl stop kioskctl-agent.service kioskctl-browser.service 2>/dev/null || true

    # Capture numeric IDs before renaming (avoids lookup failures post-rename)
    OLD_UID="$(id -u kioskctl)"
    OLD_GID="$(getent group kioskctl | cut -d: -f3)"

    # Rename user: change login name and move home directory
    usermod -l kiosk -d "$VAR_LIB_KIOSK" -m kioskctl
    # Rename group
    groupmod -n kiosk kioskctl
    # Fix ownership of the renamed home directory
    chown -R "${OLD_UID}:${OLD_GID}" "$VAR_LIB_KIOSK"
    # Update shell to a real shell for systemd interactive session
    usermod -s "$USR_SBIN_NOLOGIN" kiosk

    # Restart units after rename
    systemctl daemon-reload
    systemctl start kioskctl-agent.service kioskctl-browser.service 2>/dev/null || true

    echo "Migration complete: kioskctl → kiosk (uid=${OLD_UID}, gid=${OLD_GID})"
  else
    echo "No existing kioskctl account found — creating fresh 'kiosk' account."
    # Fresh install — create kiosk user/group
    getent group kiosk >/dev/null 2>&1 || groupadd --system kiosk
    id kiosk >/dev/null 2>&1 || useradd --system --gid kiosk --home-dir "$VAR_LIB_KIOSK" --create-home --shell "$USR_SBIN_NOLOGIN" kiosk
  fi
fi

# Add kiosk to supplementary groups (seat, video, render, input, audio)
for group in seat video render input audio; do
  getent group "$group" >/dev/null 2>&1 && usermod -a -G "$group" kiosk
done

# Backup existing config
[ ! -f "${ETC_KIOSKCTL}/config.yaml" ] || cp -a "${ETC_KIOSKCTL}/config.yaml" "${ETC_KIOSKCTL}/config.yaml.backup-${STAMP}"

# Create directories (ownership: kiosk group for data dirs)
install -d -m 0755 "$TARGET/web" "$TARGET/scripts" "${ETC_KIOSKCTL}/plugins.d" "$VAR_LIB_KIOSK/screensaver" "$VAR_LIB_KIOSKCTL/plugins" "$RUN_KIOSKCTL"

# --- Install supporting files (release-download mode) ---
if [ -n "${KIOSKCTL_BINARY:-}" ]; then
  # Local-binary mode — no tarball; files must come from elsewhere.
  :
else
  # Extract the release tarball into the target directory.
  mkdir -p "$TARGET"
  tar -xzf "$ARCHIVE_DIR/../kioskctl-files.tar.gz" -C "$TARGET" 2>/dev/null || true
fi

# Install binary
install -m 0755 "$BIN" "${USR_LOCAL_BIN}/kioskctl"

# Install default config if none exists
if [ ! -f "${ETC_KIOSKCTL}/config.yaml" ]; then
  CONFIG_SRC="${KIOSKCTL_BINARY:+/dev/null}"
  if [ -z "$CONFIG_SRC" ]; then
    CONFIG_SRC="$ARCHIVE_DIR/examples/config.yaml"
  fi
  if [ -f "$CONFIG_SRC" ]; then
    install -m 0640 -o root -g kiosk "$CONFIG_SRC" "${ETC_KIOSKCTL}/config.yaml"
  fi
fi

# TLS certificates (self-signed, for local use only)
CERT_DIR="${ETC_KIOSKCTL}/tls"
install -d -m 0700 "$CERT_DIR"
openssl req -x509 -newkey rsa:4096 -keyout "$CERT_DIR/server.key" -out "$CERT_DIR/server.crt" \
    -days 365 -nodes -subj "/CN=kioskctl" 2>/dev/null
chown -R root:kiosk "$CERT_DIR"

echo "Verifying config..."
"${USR_LOCAL_BIN}/kioskctl" --config "${ETC_KIOSKCTL}/config.yaml" check-config

# --- Systemd units ---
if [ -n "${KIOSKCTL_BINARY:-}" ]; then
  # Local-binary mode — units must be provided by caller.
  :
else
  install -m 0644 "$TARGET/systemd/kioskctl-agent.service" "${ETC_SYSTEMD}/"
  install -m 0644 "$TARGET/systemd/kioskctl-browser.service" "${ETC_SYSTEMD}/"
fi

# Start services
systemctl enable --now kioskctl-agent.service
systemctl enable --now kioskctl-browser.service

echo "kioskctl installed. Backup suffix: $STAMP"
