#!/bin/bash
# /opt/kioskctl/install.sh — installer for KioskCTL
# Download and install a prebuilt binary from the latest Forgejo release,
# or install a local binary when KIOSKCTL_BINARY is set. In local-binary mode
# the companion files (examples/, scripts/, systemd/, web/) are taken from the
# directory that contains this script, i.e. a release bundle or a checkout.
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
# --activate: enable kiosk mode and start the Browser at the end of this run.
DRY_RUN=false
ACTIVATE=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --activate) ACTIVATE=true ;;
  esac
done

# --- Install target ---
# Unit files hard-code /opt/kioskctl, so any other target would leave a broken
# Kiosk. Custom targets are a later feature; refuse before touching anything.
DEFAULT_TARGET=/opt/kioskctl
if [ -n "${KIOSKCTL_TARGET:-}" ] && [ "${KIOSKCTL_TARGET%/}" != "$DEFAULT_TARGET" ]; then
  echo "Error: KIOSKCTL_TARGET=${KIOSKCTL_TARGET} is not supported. The systemd units expect ${DEFAULT_TARGET}; unset KIOSKCTL_TARGET and rerun. Nothing was changed." >&2
  exit 2
fi
TARGET=$DEFAULT_TARGET

# Refuse ambiguous ownership before package installs, downloads or filesystem writes.
if id kiosk >/dev/null 2>&1 && id kioskctl >/dev/null 2>&1; then
  echo "Error: both 'kiosk' and 'kioskctl' system accounts exist. Resolve the conflict before installing." >&2
  exit 2
fi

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
  # Local-binary mode — no download; companion files come from beside this script.
  BIN="$KIOSKCTL_BINARY"
  case "${BASH_SOURCE[0]}" in
    */*) SOURCE_DIR="${BASH_SOURCE[0]%/*}" ;;
    *) SOURCE_DIR=. ;;
  esac
  SOURCE_DIR=$(cd "$SOURCE_DIR" && pwd)
else
  # Release-download mode. Everything is fetched into a staging directory so
  # nothing is installed before the bundle has been validated.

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

  STAGING=$(mktemp -d)
  trap 'rm -rf "$STAGING"' EXIT
  BIN="$STAGING/${BIN_NAME}"
  SOURCE_DIR="$STAGING/files"

  # --- Download binary ---
  echo "Downloading kioskctl v${VERSION} for ${ARCH}…"
  if ! curl -fsSLo "$BIN" "$BIN_URL"; then
    echo "Error: failed to download binary from $BIN_URL" >&2
    exit 1
  fi

  # --- Verify checksum ---
  echo "Verifying checksum…"
  if ! curl -fsSLo "$STAGING/SHA256SUMS" "$CHECKSUMS_URL"; then
    echo "Error: failed to download SHA256SUMS — aborting install." >&2
    exit 1
  fi
  if ! grep -q "$BIN_NAME" "$STAGING/SHA256SUMS" || \
     ! (cd "$STAGING" && sha256sum -c --ignore-missing SHA256SUMS 2>/dev/null) | grep -q "$BIN_NAME: OK"; then
    echo "Error: SHA256 checksum mismatch for $BIN_NAME" >&2
    exit 1
  fi
  chmod 0755 "$BIN"

  # --- Download supporting-files tarball ---
  echo "Downloading supporting files…"
  if ! curl -fsSLo "$STAGING/kioskctl-files.tar.gz" "$ARCHIVE_URL"; then
    echo "Error: failed to download supporting files from $ARCHIVE_URL" >&2
    exit 1
  fi
  mkdir "$SOURCE_DIR"
  tar -xzf "$STAGING/kioskctl-files.tar.gz" -C "$SOURCE_DIR"
fi

# --- Validate the bundle before any account or file changes ---
if [ ! -f "$BIN" ] || [ ! -x "$BIN" ] || ! "$BIN" --version >/dev/null 2>&1; then
  echo "Error: invalid kioskctl binary $BIN (missing, not executable, or '--version' failed). Nothing was changed." >&2
  exit 1
fi

COMPANION_FILES=(
  examples/config.yaml
  scripts/kioskctl-session
  systemd/kioskctl-agent.service
  systemd/kioskctl-browser.service
  web/index.html
  web/app.js
  web/style.css
)
missing=""
for file in "${COMPANION_FILES[@]}"; do
  [ -f "$SOURCE_DIR/$file" ] || missing="$missing $file"
done
if [ -n "$missing" ]; then
  echo "Error: required companion files missing from $SOURCE_DIR:$missing. Nothing was changed." >&2
  exit 1
fi

# The config the Kiosk will run with: the existing one, or the shipped default.
CONFIG=/etc/kioskctl/config.yaml
EFFECTIVE_CONFIG=$CONFIG
[ -f "$EFFECTIVE_CONFIG" ] || EFFECTIVE_CONFIG="$SOURCE_DIR/examples/config.yaml"
if ! "$BIN" --config "$EFFECTIVE_CONFIG" check-config >/dev/null; then
  echo "Error: $EFFECTIVE_CONFIG is not a valid kioskctl config. Nothing was changed." >&2
  exit 1
fi

if ! PRINTED_CONFIG=$("$BIN" --config "$EFFECTIVE_CONFIG" print-config); then
  echo "Error: could not read $EFFECTIVE_CONFIG with 'kioskctl print-config'. Nothing was changed." >&2
  exit 1
fi

# state_dir VAR KEY DEFAULT — set VAR to a kiosk-owned directory from the config.
# print-config emits YAML with two-space nesting; user_data_dir (browser) and
# image_dir (screensaver) each occur once. The directory is handed to the Kiosk
# Account, so it must be a subdirectory of /var/lib/kioskctl (outside plugins/)
# or of the account home /var/lib/kiosk, reached without symlinks.
state_dir() {
  local -n _dir=$1
  local key=$2 path part
  _dir=$(sed -n "s/^  ${key#*.}: *//;T;s/^[\"']//;s/[\"']\$//;p;q" <<< "$PRINTED_CONFIG")
  case "$_dir" in
    ""|auto|"~"|null) _dir=$3 ;;
  esac
  _dir=${_dir%/}
  case "$_dir/" in
    */./*|*/../*|*//*) ;;
    /var/lib/kioskctl/plugins/*) ;;
    /var/lib/kioskctl/?*|/var/lib/kiosk/?*)
      local -a parts
      IFS=/ read -ra parts <<< "${_dir#/var/lib/}"
      path=/var/lib
      for part in "${parts[@]}"; do
        path="$path/$part"
        if [ -L "$path" ]; then
          echo "Error: $key '$_dir' passes through the symlink $path. Nothing was changed." >&2
          exit 1
        fi
      done
      return 0 ;;
  esac
  echo "Error: $key '$_dir' is not supported: kiosk-owned state must be a subdirectory of /var/lib/kioskctl (not plugins/) or /var/lib/kiosk. Nothing was changed." >&2
  exit 1
}
state_dir PROFILE_DIR browser.user_data_dir /var/lib/kioskctl/chromium
state_dir SCREENSAVER_DIR screensaver.image_dir /var/lib/kioskctl/screensaver

# A Fresh Install has neither account. Only then (or with --activate) does the
# installer decide whether the Browser runs; Upgrades and reruns keep the choice.
FRESH_INSTALL=false
if ! id kiosk >/dev/null 2>&1 && ! id kioskctl >/dev/null 2>&1; then
  FRESH_INSTALL=true
fi

# --- Install runtime packages ---
install_runtime_packages

# --- User / group ---
STAMP="$(date +%Y%m%d-%H%M%S)"

# Check whether a kiosk user already exists before creating or migrating
if id kiosk >/dev/null 2>&1; then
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
    OLD_GID="$(id -g kioskctl)"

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
[ ! -f "$CONFIG" ] || cp -a "$CONFIG" "${CONFIG}.backup-${STAMP}"

# --- Application files (root-owned) ---
install -d -m 0755 "$TARGET" "$TARGET/web" "$TARGET/scripts" \
  /etc/kioskctl /etc/kioskctl/plugins.d /etc/systemd/system \
  /var/lib/kioskctl /var/lib/kioskctl/plugins /run/kioskctl
install -m 0644 "$SOURCE_DIR/web/index.html" "$SOURCE_DIR/web/app.js" "$SOURCE_DIR/web/style.css" "$TARGET/web/"
install -m 0755 "$SOURCE_DIR/scripts/kioskctl-session" "$TARGET/scripts/"
install -m 0755 "$BIN" /usr/local/bin/kioskctl

# Install default config if none exists: root-owned, readable by the Browser session.
if [ ! -f "$CONFIG" ]; then
  install -m 0640 -o root -g kiosk "$SOURCE_DIR/examples/config.yaml" "$CONFIG"
fi

# --- Kiosk-written state (owned by the Kiosk Account, not recursive) ---
install -d -m 0700 -o kiosk -g kiosk "$PROFILE_DIR"
install -d -m 0755 -o kiosk -g kiosk "$SCREENSAVER_DIR"

# TLS certificates (self-signed, for local use only)
CERT_DIR=/etc/kioskctl/tls
install -d -m 0700 "$CERT_DIR"
openssl req -x509 -newkey rsa:4096 -keyout "$CERT_DIR/server.key" -out "$CERT_DIR/server.crt" \
    -days 365 -nodes -subj "/CN=kioskctl" 2>/dev/null
chown -R root:kiosk "$CERT_DIR"

echo "Verifying config..."
/usr/local/bin/kioskctl --config "$CONFIG" check-config

# --- Systemd units ---
install -m 0644 "$SOURCE_DIR/systemd/kioskctl-agent.service" "$SOURCE_DIR/systemd/kioskctl-browser.service" /etc/systemd/system/
systemctl daemon-reload

# Start the Agent
systemctl enable --now kioskctl-agent.service

# Xwayland is optional: the Browser runs as a native Wayland client.
if ! command -v Xwayland >/dev/null 2>&1; then
  echo "Warning: Xwayland is not installed. Cage logs a harmless Xwayland error, and X11-only Launcher Apps cannot start. Install it with: sudo pacman -S xorg-xwayland" >&2
fi

# --- Browser activation ---
if $ACTIVATE; then
  echo "Activating kiosk mode and starting the Browser…"
  /usr/local/bin/kioskctl --config "$CONFIG" enable
  systemctl enable --now kioskctl-browser.service
elif $FRESH_INSTALL; then
  echo "The Browser is not started: kiosk mode is off until you configure and enable it."
  echo "To activate: sudo kioskctl enable && sudo systemctl enable --now kioskctl-browser.service"
else
  echo "Kept the existing Browser activation state."
fi

echo "kioskctl installed. Backup suffix: $STAMP"
