#!/bin/sh
set -eu
[ "$(id -u)" -eq 0 ] || { echo "Run as root: sudo ./install.sh" >&2; exit 1; }

# Require an Arch Linux host
if ! grep -q '^ID=arch$' /etc/os-release 2>/dev/null; then
  echo "Error: kioskctl requires Arch Linux (ID=arch in /etc/os-release)" >&2
  exit 1
fi

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${KIOSKCTL_TARGET:-/opt/kioskctl}
BIN=${KIOSKCTL_BINARY:-$ROOT/target/release/kioskctl}
if [ ! -x "$BIN" ]; then command -v cargo >/dev/null 2>&1 || { echo "Rust 1.88+ is required, or set KIOSKCTL_BINARY." >&2; exit 1; }; (cd "$ROOT" && cargo build --release); fi
getent group kioskctl >/dev/null 2>&1 || groupadd --system kioskctl
id kioskctl >/dev/null 2>&1 || useradd --system --gid kioskctl --home-dir /var/lib/kioskctl --create-home --shell /usr/sbin/nologin kioskctl
for group in seat video render input audio; do
  getent group "$group" >/dev/null 2>&1 && usermod -a -G "$group" kioskctl
done
STAMP=$(date +%Y%m%d-%H%M%S)
[ ! -d "$TARGET" ] || cp -a "$TARGET" "${TARGET}.backup-${STAMP}"
[ ! -f /etc/kioskctl/config.yaml ] || cp -a /etc/kioskctl/config.yaml "/etc/kioskctl/config.yaml.backup-${STAMP}"
install -d -m 0755 "$TARGET/web" "$TARGET/scripts" /etc/kioskctl/plugins.d /var/lib/kioskctl/screensaver /var/lib/kioskctl/plugins /run/kioskctl
install -m 0755 "$BIN" /usr/local/bin/kioskctl
cp -a "$ROOT/web/." "$TARGET/web/"; cp -a "$ROOT/scripts/." "$TARGET/scripts/"
if [ ! -f /etc/kioskctl/config.yaml ]; then install -m 0640 -o root -g kioskctl "$ROOT/examples/config.yaml" /etc/kioskctl/config.yaml; fi

# Generate a self-signed TLS certificate for the management API
CERT_DIR=/etc/kioskctl/tls
install -d -m 0750 "$CERT_DIR"
if [ ! -f "$CERT_DIR/server.pem" ]; then
  openssl req -x509 -newkey rsa:2048 -keyout "$CERT_DIR/server.key" -out "$CERT_DIR/server.pem" \
    -days 365 -nodes -subj "/CN=kioskctl" 2>/dev/null
  chown -R root:kioskctl "$CERT_DIR"
  chmod 0600 "$CERT_DIR/server.key"
  chmod 0644 "$CERT_DIR/server.pem"
fi

/usr/local/bin/kioskctl --config /etc/kioskctl/config.yaml check-config
install -m 0644 "$ROOT/systemd/kioskctl-agent.service" /etc/systemd/system/
install -m 0644 "$ROOT/systemd/kioskctl-browser.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now kioskctl-agent.service
systemctl enable --now kioskctl-browser.service
echo "kioskctl 0.6.0 installed. Backup suffix: $STAMP"
