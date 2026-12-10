#!/bin/bash
# /opt/kioskctl/install.sh — installer for KioskCTL
# Download and install a prebuilt binary from the latest Forgejo release,
# or install a local binary when KIOSKCTL_BINARY is set.
set -euo pipefail

# --- Version ---
# Usage:  sudo ./install.sh --version=TAG   (default: latest release)
VERSION="latest"
for arg in "$@"; do
  case "$arg" in
    --version=*|--version ) VERSION="${arg#*=}" ;;
    *v[0-9]* ) VERSION="$arg" ;;
  esac
done
[ "$VERSION" = "latest" ] || VERSION="${VERSION#v}"

# --- Runtime packages (grouped by purpose) ---
# Separate from build-only packages (Rust, cargo, gcc, etc.).
# Already-installed packages are left alone (pacman --needed).

# Kiosk runtime: cage, chromium, wlr-randr, seatd, mesa
declare -a RUNTIME_KIOSK=(cage chromium wlr-randr seatd mesa)

# Audio: pipewire, pipewire-audio, pipewire-alsa, pipewire-pulse, wireplumber,
#         alsa-card-profiles, alsa-utils, rtkit
declare -a RUNTIME_AUDIO=(pipewire pipewire-audio pipewire-alsa pipewire-pulse wireplumber alsa-card-profiles alsa-utils rtkit)

# Utilities: brightnessctl, ca-certificates, curl, unzip
declare -a RUNTIME_UTILITIES=(brightnessctl ca-certificates curl unzip)

# Fonts: noto-fonts, noto-fonts-emoji
declare -a RUNTIME_FONTS=(noto-fonts noto-fonts-emoji)

# All runtime packages (concatenated from groups)
declare -a RUNTIME_ALL=(
  "${RUNTIME_KIOSK[@]}"
  "${RUNTIME_AUDIO[@]}"
  "${RUNTIME_UTILITIES[@]}"
  "${RUNTIME_FONTS[@]}"
)

# --- Flags ---
DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
  esac
done

# --- Override ---
TARGET=${KIOSKCTL_TARGET:-/opt/kioskctl}
RELEASE_DIR="$TARGET/.kioskctl-release"
ARCHIVE_DIR="$RELEASE_DIR/files"

# --- Install runtime packages (Arch pacman) ---
# Available in both local-binary and release-download modes.
# --dry-run prints the grouped list and exits 0 without installing.
install_runtime_packages() {
  if $DRY_RUN; then
    echo "Would install the following runtime packages:"
    echo ""
    echo "Kiosk runtime:"
    printf '  %s\n' "${RUNTIME_KIOSK[@]}"
    echo ""
    echo "Audio:"
    printf '  %s\n' "${RUNTIME_AUDIO[@]}"
    echo ""
    echo "Utilities:"
    printf '  %s\n' "${RUNTIME_UTILITIES[@]}"
    echo ""
    echo "Fonts:"
    printf '  %s\n' "${RUNTIME_FONTS[@]}"
    echo ""
    echo "Total: ${#RUNTIME_ALL[@]} packages"
    return 0
  fi

  echo "Installing runtime packages… (pacman --needed)"
  local failed=""
  for group_name in kiosk audio utilities fonts; do
    local -n _group="RUNTIME_${group_name^^}"
    echo "  Installing ${group_name} group (${#_group[@]} packages)…"
    if ! pacman --needed -Sy "${_group[@]}" --noconfirm 2>&1; then
      echo "Error: pacman failed while installing ${group_name} group: ${_group[*]}" >&2
      failed="yes"
    fi
  done

  if [ -n "$failed" ]; then
    echo "Error: one or more runtime packages failed to install." >&2
    echo "Run 'pacman -Qs <package>' to check which packages are available." >&2
    exit 1
  fi
  echo "Runtime packages installed."
}

if [ -n "${KIOSKCTL_BINARY:-}" ]; then
  # Local-binary mode — no download, no tarball.
  # The caller is responsible for providing config, systemd units, and web assets.
  BIN="$KIOSKCTL_BINARY"
  install_runtime_packages
else
  # Release-download mode.

  # --- OS check ---
  if ! grep -q '^ID=arch' /etc/os-release 2>/dev/null; then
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

  # --- Install runtime packages ---
  install_runtime_packages

  BIN="/tmp/${BIN_NAME}"
fi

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
install -m 0755 "$BIN" /usr/local/bin/kioskctl

# Install default config if none exists
if [ ! -f /etc/kioskctl/config.yaml ]; then
  CONFIG_SRC="${KIOSKCTL_BINARY:+/dev/null}"
  if [ -z "$CONFIG_SRC" ]; then
    CONFIG_SRC="$ARCHIVE_DIR/examples/config.yaml"
  fi
  if [ -f "$CONFIG_SRC" ]; then
    install -m 0640 -o root -g kiosk "$CONFIG_SRC" /etc/kioskctl/config.yaml
  fi
fi

# TLS certificates (self-signed, for local use only)
CERT_DIR=/etc/kioskctl/tls
install -d -m 0700 "$CERT_DIR"
openssl req -x509 -newkey rsa:4096 -keyout "$CERT_DIR/server.key" -out "$CERT_DIR/server.crt" \
    -days 365 -nodes -subj "/CN=kioskctl" 2>/dev/null
chown -R root:kiosk "$CERT_DIR"

echo "Verifying config..."
/usr/local/bin/kioskctl --config /etc/kioskctl/config.yaml check-config

# --- Systemd units ---
if [ -n "${KIOSKCTL_BINARY:-}" ]; then
  # Local-binary mode — units must be provided by caller.
  :
else
  install -m 0644 "$TARGET/systemd/kioskctl-agent.service" /etc/systemd/system/
  install -m 0644 "$TARGET/systemd/kioskctl-browser.service" /etc/systemd/system/
fi

# Start services
systemctl enable --now kioskctl-agent.service
systemctl enable --now kioskctl-browser.service

echo "kioskctl installed. Backup suffix: $STAMP"
