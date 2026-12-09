#!/bin/bash
# /opt/kioskctl/install.sh — installer for KioskCTL 0.6.0
set -euo pipefail

if ! grep -q '^ID=arch' /etc/os-release 2>/dev/null; then
  echo "Error: kioskctl requires Arch Linux (ID=arch in /etc/os-release)" >&2
  exit 1
fi

ROOT="$(cd "$(dirname "$0")" && pwd)"
TARGET=${KIOSKCTL_TARGET:-/opt/kioskctl}
BIN=${KIOSKCTL_BINARY:-$ROOT/target/release/kioskctl}

# --- User / group ---
STAMP="$(date +%Y%m%d-%H%M%S)"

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
    usermod -l kiosk -d /var/lib/kiosk -m kioskctl
    # Rename group
    groupmod -n kiosk kioskctl
    # Fix ownership of the renamed home directory
    chown -R "${OLD_UID}:${OLD_GID}" /var/lib/kiosk
    # Update shell to a real shell for systemd interactive session
    usermod -s /usr/sbin/nologin kiosk

    # Restart units after rename
    systemctl daemon-reload
    systemctl start kioskctl-agent.service kioskctl-browser.service 2>/dev/null || true

    echo "Migration complete: kioskctl → kiosk (uid=${OLD_UID}, gid=${OLD_GID})"
  else
    echo "No existing kioskctl account found — creating fresh 'kiosk' account."
    # Fresh install — create kiosk user/group
    getent group kiosk >/dev/null 2>&1 || groupadd --system kiosk
    id kiosk >/dev/null 2>&1 || useradd --system --gid kiosk --home-dir /var/lib/kiosk --create-home --shell /usr/sbin/nologin kiosk
  fi
fi

# Add kiosk to supplementary groups (seat, video, render, input, audio)
for group in seat video render input audio; do
  getent group "$group" >/dev/null 2>&1 && usermod -a -G "$group" kiosk
done

# Backup existing config
[ ! -f /etc/kioskctl/config.yaml ] || cp -a /etc/kioskctl/config.yaml "/etc/kioskctl/config.yaml.backup-${STAMP}"

# Create directories (ownership: kiosk group for data dirs)
install -d -m 0755 "$TARGET/web" "$TARGET/scripts" /etc/kioskctl/plugins.d /var/lib/kiosk/screensaver /var/lib/kioskctl/plugins /run/kioskctl

# Install binary
install -m 0755 "$BIN" /usr/local/bin/kioskctl

# Install default config if none exists
if [ ! -f /etc/kioskctl/config.yaml ]; then install -m 0640 -o root -g kiosk "$ROOT/examples/config.yaml" /etc/kioskctl/config.yaml; fi

# TLS certificates (self-signed, for local use only)
CERT_DIR=/etc/kioskctl/tls
install -d -m 0700 "$CERT_DIR"
openssl req -x509 -newkey rsa:4096 -keyout "$CERT_DIR/server.key" -out "$CERT_DIR/server.crt" \
    -days 365 -nodes -subj "/CN=kioskctl" 2>/dev/null
chown -R root:kiosk "$CERT_DIR"

echo "Verifying config..."
/usr/local/bin/kioskctl --config /etc/kioskctl/config.yaml check-config

# --- Systemd units ---
install -m 0644 "$ROOT/systemd/kioskctl-agent.service" /etc/systemd/system/
install -m 0644 "$ROOT/systemd/kioskctl-browser.service" /etc/systemd/system/

# Start services
systemctl enable --now kioskctl-agent.service
systemctl enable --now kioskctl-browser.service

echo "kioskctl 0.6.0 installed. Backup suffix: $STAMP"
