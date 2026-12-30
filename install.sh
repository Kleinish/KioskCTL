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
# No Drivers: hardware-facing packages (mesa, the PipeWire/ALSA audio stack,
# Intel/AMD GPU and firmware packages) are the Operator's to install, so a
# Fresh Install never overrides their GPU or audio choice. See
# docs/INSTALLATION.md.

# Kiosk runtime: cage, chromium, wlr-randr, seatd
declare -a RUNTIME_KIOSK=(cage chromium wlr-randr seatd)

# Utilities: brightnessctl, ca-certificates, curl, unzip
declare -a RUNTIME_UTILITIES=(brightnessctl ca-certificates curl unzip)

# Fonts: noto-fonts, noto-fonts-emoji
declare -a RUNTIME_FONTS=(noto-fonts noto-fonts-emoji)

# All runtime packages (concatenated from groups)
declare -a RUNTIME_ALL=(
  "${RUNTIME_KIOSK[@]}"
  "${RUNTIME_UTILITIES[@]}"
  "${RUNTIME_FONTS[@]}"
)

# --- Flags ---
# --activate: start SeatD, enable kiosk mode and start the Browser at the end of this run.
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
# --dry-run prints the grouped list (print_runtime_packages) and exits 0 at
# the call site, before any package, account or file is changed.
print_runtime_packages() {
  echo "Would install the following runtime packages:"
  echo ""
  echo "Kiosk runtime:"
  printf '  %s\n' "${RUNTIME_KIOSK[@]}"
  echo ""
  echo "Utilities:"
  printf '  %s\n' "${RUNTIME_UTILITIES[@]}"
  echo ""
  echo "Fonts:"
  printf '  %s\n' "${RUNTIME_FONTS[@]}"
  echo ""
  echo "Total: ${#RUNTIME_ALL[@]} packages"
  echo ""
  echo "Drivers (GPU and audio packages) are not installed: install them yourself, see docs/INSTALLATION.md."
}

install_runtime_packages() {
  echo "Installing runtime packages… (pacman --needed)"
  local failed=""
  for group_name in kiosk utilities fonts; do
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

# TLS pair: generated only when both files are absent. A complete pair is kept
# as it is; half a pair is never overwritten, so the install stops here.
CERT_DIR=/etc/kioskctl/tls
TLS_CERT=$CERT_DIR/server.crt
TLS_KEY=$CERT_DIR/server.key
tls_exists() { [ -e "$1" ] || [ -L "$1" ]; }
GENERATE_TLS=false
if tls_exists "$TLS_CERT" && tls_exists "$TLS_KEY"; then
  :
elif tls_exists "$TLS_CERT" || tls_exists "$TLS_KEY"; then
  if tls_exists "$TLS_CERT"; then tls_lone=$TLS_CERT tls_missing=$TLS_KEY; else tls_lone=$TLS_KEY tls_missing=$TLS_CERT; fi
  echo "Error: $tls_lone exists but $tls_missing does not. The installer never overwrites half of a TLS pair: restore $tls_missing, or move $tls_lone aside so that a new self-signed pair is generated. Nothing was changed." >&2
  exit 2
else
  GENERATE_TLS=true
fi

# A Fresh Install has neither account. Only then (or with --activate) does the
# installer decide whether the Browser runs; Upgrades and reruns keep the choice.
FRESH_INSTALL=false
if ! id kiosk >/dev/null 2>&1 && ! id kioskctl >/dev/null 2>&1; then
  FRESH_INSTALL=true
fi

# A Legacy Account (kioskctl) without a Kiosk Account is renamed in place. Check
# that the rename can succeed before anything is stopped or changed: the
# primary group must be the kioskctl group, and no kiosk group may exist.
LEGACY_MIGRATION=false
KIOSK_UNITS=(kioskctl-agent.service kioskctl-browser.service)
RESTART_UNITS=()
if ! id kiosk >/dev/null 2>&1 && id kioskctl >/dev/null 2>&1; then
  LEGACY_MIGRATION=true
  LEGACY_UID=$(id -u kioskctl)
  LEGACY_GID=$(id -g kioskctl)
  if ! legacy_group=$(getent group kioskctl); then
    echo "Error: the 'kioskctl' account exists but the 'kioskctl' group does not. Migrate the account by hand. Nothing was changed." >&2
    exit 2
  fi
  IFS=: read -r _ _ legacy_group_gid _ <<< "$legacy_group"
  if [ "$legacy_group_gid" != "$LEGACY_GID" ]; then
    echo "Error: the primary group of 'kioskctl' (gid $LEGACY_GID) is not the 'kioskctl' group (gid $legacy_group_gid). Migrate the account by hand. Nothing was changed." >&2
    exit 2
  fi
  if getent group kiosk >/dev/null 2>&1; then
    echo "Error: a 'kiosk' group already exists next to the 'kioskctl' account, so the group cannot be renamed. Resolve the conflict before installing. Nothing was changed." >&2
    exit 2
  fi
  if [ -e /var/lib/kiosk ] || [ -L /var/lib/kiosk ]; then
    echo "Error: /var/lib/kiosk already exists, so it cannot become the new home of the 'kioskctl' account. Move it aside before installing. Nothing was changed." >&2
    exit 2
  fi
fi

# What this bundle deploys, and where. Root-owned; compared on every rerun.
DEPLOY_SRC=("$BIN" "$SOURCE_DIR/scripts/kioskctl-session")
DEPLOY_DST=(/usr/local/bin/kioskctl "$TARGET/scripts/kioskctl-session")
for file in index.html app.js style.css; do
  DEPLOY_SRC+=("$SOURCE_DIR/web/$file") DEPLOY_DST+=("$TARGET/web/$file")
done
for unit in kioskctl-agent.service kioskctl-browser.service; do
  DEPLOY_SRC+=("$SOURCE_DIR/systemd/$unit") DEPLOY_DST+=("/etc/systemd/system/$unit")
done

# same_content A B — both are regular files with the same SHA-256 checksum.
same_content() {
  local a b
  [ -f "$1" ] && [ -f "$2" ] || return 1
  a=$(sha256sum < "$1") && b=$(sha256sum < "$2") && [ "$a" = "$b" ]
}

# A rerun is unchanged when the Kiosk Account exists (no migration) and the
# installed binary, web assets, session script and units have the checksums of
# this bundle, with the config, the TLS pair and the state directories in place.
# An unchanged rerun deploys nothing and restarts nothing. Any difference is an
# Upgrade: redeploy and restart.
UNCHANGED=false
if ! $FRESH_INSTALL && ! $LEGACY_MIGRATION && [ -f "$CONFIG" ] && ! $GENERATE_TLS \
   && [ -d "$PROFILE_DIR" ] && [ -d "$SCREENSAVER_DIR" ]; then
  UNCHANGED=true
  for i in "${!DEPLOY_SRC[@]}"; do
    same_content "${DEPLOY_SRC[i]}" "${DEPLOY_DST[i]}" || { UNCHANGED=false; break; }
  done
fi
UPGRADE=false
if ! $UNCHANGED && ! $FRESH_INSTALL && ! $LEGACY_MIGRATION; then
  UPGRADE=true
fi

# --- Obsolete tty1 autologin drop-in ---
# KioskCTL 0.3–0.5 installed this getty@tty1 drop-in. Console autologin is no
# longer supported, and after the Legacy Account migration it names an account
# that no longer exists. Only the exact shipped file is removed: its SHA-256
# covers all four lines, including the final newline:
#   [Service]
#   ExecStart=
#   ExecStart=-/sbin/agetty --autologin kioskctl --noclear %I $TERM
#   Type=idle
# Any other content, a symlink, other .conf files and the installer's old
# .kioskctl-autologin-* temporary files are left alone.
GETTY_DROPIN_DIR="/etc/systemd/system/getty@tty1.service.d"
OBSOLETE_AUTOLOGIN="$GETTY_DROPIN_DIR/kioskctl-autologin.conf"
OBSOLETE_AUTOLOGIN_SHA256=a3828e6d5ffba0820e6492a5c7eb6673b3a5214c7cf0f10780263b5385c58c74
AUTOLOGIN_REMOVED=false
remove_obsolete_autologin() {
  local sum conf failed=false
  # A failed read or removal is reported and does not stop the install: the
  # drop-in only affects the tty1 console, not the Kiosk.
  if [ -f "$OBSOLETE_AUTOLOGIN" ] && [ ! -L "$OBSOLETE_AUTOLOGIN" ] \
     && sum=$(sha256sum < "$OBSOLETE_AUTOLOGIN" 2>/dev/null) \
     && [ "${sum%% *}" = "$OBSOLETE_AUTOLOGIN_SHA256" ]; then
    if rm -f -- "$OBSOLETE_AUTOLOGIN"; then
      AUTOLOGIN_REMOVED=true
      echo "Removed the obsolete tty1 autologin drop-in $OBSOLETE_AUTOLOGIN (installed by KioskCTL 0.3–0.5)."
    else
      echo "Warning: could not remove the obsolete tty1 autologin drop-in $OBSOLETE_AUTOLOGIN. Remove it by hand, then run 'sudo systemctl daemon-reload'." >&2
      failed=true
    fi
  fi
  for conf in "$GETTY_DROPIN_DIR"/*.conf; do
    [ -e "$conf" ] || [ -L "$conf" ] || continue
    if [ "$conf" = "$OBSOLETE_AUTOLOGIN" ]; then
      $failed || echo "Warning: kept $conf: it is not the drop-in KioskCTL 0.3–0.5 installed (its content differs, it is not a regular file, or it could not be read). Console autologin is not supported; if you do not need it, remove it and run 'sudo systemctl daemon-reload'." >&2
    else
      echo "Kept $conf: not installed by KioskCTL; it still changes getty@tty1.service."
    fi
  done
}

# Where to look when a stop, start or migration step fails.
diagnose_hint() {
  local unit journal=()
  for unit in "${KIOSK_UNITS[@]}"; do journal+=(-u "$unit"); done
  echo "check 'systemctl status ${KIOSK_UNITS[*]}' and 'journalctl -b ${journal[*]}'"
}

# Report a failed Legacy Account migration step: the Kiosk's state and how to
# recover. Called only once the units may have been stopped. Until the rename
# starts, the old setup can simply be started again.
MIGRATION_RENAMED=false
abort_migration() {
  local what=$1 state=$2
  echo "Error: $what" >&2
  echo "State: $state" >&2
  echo "Recover: $(diagnose_hint), fix the cause, then rerun this installer." >&2
  if ! $MIGRATION_RENAMED && ((${#RESTART_UNITS[@]})); then
    echo "To run the previous setup again instead: sudo systemctl start ${RESTART_UNITS[*]}" >&2
  elif ((${#RESTART_UNITS[@]})); then
    echo "Units that were running before the migration: ${RESTART_UNITS[*]}" >&2
  fi
  exit 1
}

# service_step DESCRIPTION COMMAND... — run a service-manager step after
# deployment; on failure, exit non-zero and say how to recover.
report_deployed_state() {
  if $LEGACY_MIGRATION; then
    echo "State: the 'kioskctl' account was already migrated to 'kiosk' (uid=${LEGACY_UID}, gid=${LEGACY_GID}), and the application files and units are deployed. KioskCTL services may not be running." >&2
  else
    echo "State: the account, application files and units are deployed. KioskCTL services may not be running." >&2
  fi
}
report_restart_units() {
  if $LEGACY_MIGRATION && ((${#RESTART_UNITS[@]})); then
    echo "Units that were running before the migration: ${RESTART_UNITS[*]}" >&2
  fi
}
service_step() {
  local what=$1
  shift
  "$@" && return 0
  echo "Error: $what failed: $*" >&2
  report_deployed_state
  echo "Recover: $(diagnose_hint), fix the cause, then run 'sudo $*' or rerun this installer." >&2
  report_restart_units
  exit 1
}

# --- Install runtime packages ---
if $DRY_RUN; then
  print_runtime_packages
  echo "Dry run: no package, account or file was changed."
  exit 0
fi
install_runtime_packages

# --- User / group ---
STAMP="$(date +%Y%m%d-%H%M%S)"

# Check whether a kiosk user already exists before creating or migrating
if id kiosk >/dev/null 2>&1; then
  echo "Account 'kiosk' already exists — skipping creation."
else
  # kiosk does not exist — check for a kioskctl account to migrate
  if $LEGACY_MIGRATION; then
    echo "Found the legacy 'kioskctl' account (uid=${LEGACY_UID}, gid=${LEGACY_GID}) — migrating to 'kiosk'."

    # Stop the units that are not already inactive (a unit that is not installed
    # reports inactive), and remember which ones were running.
    stop_units=()
    for unit in "${KIOSK_UNITS[@]}"; do
      state=$(systemctl is-active "$unit") || :
      case $state in
        inactive) ;;
        active|activating|reloading) RESTART_UNITS+=("$unit"); stop_units+=("$unit") ;;
        *) stop_units+=("$unit") ;;
      esac
    done
    if ((${#stop_units[@]})); then
      echo "Stopping ${stop_units[*]} before migration…"
      systemctl stop "${stop_units[@]}" || abort_migration \
        "'systemctl stop ${stop_units[*]}' failed; the migration was not started." \
        "nothing was renamed or deployed; the 'kioskctl' account and its files are unchanged. Some units may already be stopped."
    fi
    # Verify: no unit may still be running under the account about to be renamed.
    for unit in "${KIOSK_UNITS[@]}"; do
      state=$(systemctl is-active "$unit") || :
      case $state in
        inactive|failed) ;;
        *) abort_migration "$unit is '${state:-unknown}' after the stop; the migration was not started." \
             "nothing was renamed or deployed; the 'kioskctl' account and its files are unchanged." ;;
      esac
    done
    # From here until daemon-reload the units are stopped: any failure reports
    # the state instead of exiting silently through set -e.
    MIGRATION_STATE="KioskCTL units are stopped; nothing was renamed or deployed."
    trap 'abort_migration "the installer failed at line $LINENO during the migration." "$MIGRATION_STATE"' ERR

    # Rename in place: the numeric UID, GID and supplementary group membership
    # are kept, so every file the Legacy Account owned now belongs to kiosk.
    # The old home /var/lib/kioskctl is also the data directory (Browser
    # profile, screensaver images, plugin data), so that data stays where the
    # config points; only the per-user settings move (see below).
    MIGRATION_RENAMED=true
    usermod -l kiosk -d /var/lib/kiosk -s /usr/sbin/nologin kioskctl || abort_migration \
      "renaming the user 'kioskctl' to 'kiosk' failed." \
      "KioskCTL units are stopped. Check 'id kioskctl' and 'id kiosk' to see whether the user was renamed."
    groupmod -n kiosk kioskctl || abort_migration \
      "renaming the group 'kioskctl' to 'kiosk' failed." \
      "KioskCTL units are stopped, the user is renamed to 'kiosk', and the group is still 'kioskctl' (gid ${LEGACY_GID}). Rename it with: sudo groupmod -n kiosk kioskctl"
    MIGRATION_STATE="KioskCTL units are stopped and the account is renamed to 'kiosk' (uid=${LEGACY_UID}, gid=${LEGACY_GID}); the new home, files and units may be only partly deployed."
    # New home, owned by numeric ID so it can never resolve to a stale name.
    # Per-user settings found through $HOME (dot-entries such as .config,
    # .local/state, .pki) move with the account; owners are kept.
    install -d -m 0700 -o "$LEGACY_UID" -g "$LEGACY_GID" /var/lib/kiosk
    home_entries=()
    for entry in /var/lib/kioskctl/.[!.]* /var/lib/kioskctl/..?*; do
      if [ -e "$entry" ] || [ -L "$entry" ]; then home_entries+=("$entry"); fi
    done
    if ((${#home_entries[@]})); then
      mv -n -- "${home_entries[@]}" /var/lib/kiosk/
    fi

    echo "Renamed kioskctl → kiosk (uid=${LEGACY_UID}, gid=${LEGACY_GID}). Home settings moved to /var/lib/kiosk; data stays in /var/lib/kioskctl."
  else
    echo "No existing kioskctl account found — creating fresh 'kiosk' account."
    # Fresh install — create kiosk user/group
    getent group kiosk >/dev/null 2>&1 || groupadd --system kiosk
    id kiosk >/dev/null 2>&1 || useradd --system --gid kiosk --home-dir /var/lib/kiosk --create-home --shell /usr/sbin/nologin kiosk
  fi
fi

# Add kiosk to supplementary groups (seat, video, render, input, audio)
# (only missing memberships, so a rerun leaves the account untouched).
kiosk_groups=" $(id -nG kiosk) "
for group in seat video render input audio; do
  if getent group "$group" >/dev/null 2>&1 && [[ $kiosk_groups != *" $group "* ]]; then
    usermod -a -G "$group" kiosk
  fi
done

# Back up the config before an Upgrade or migration, only when it differs from
# the newest backup. The installer itself never rewrites an existing config.
# Only the installer's own backup-YYYYmmdd-HHMMSS[-N] names count, ordered by
# timestamp and then N (not by glob order, which puts -10 before -2).
backup_config() {
  local backup newest="" newest_key=-1 newest_n=-1 key n name
  [ -f "$CONFIG" ] || return 0
  for backup in "$CONFIG".backup-*; do
    [ -f "$backup" ] || continue
    [[ ${backup#"$CONFIG".backup-} =~ ^([0-9]{8})-([0-9]{6})(-([0-9]+))?$ ]] || continue
    key=$((10#${BASH_REMATCH[1]}${BASH_REMATCH[2]})) n=$((10#${BASH_REMATCH[4]:-0}))
    if ((key > newest_key || (key == newest_key && n > newest_n))); then
      newest=$backup newest_key=$key newest_n=$n
    fi
  done
  if [ -n "$newest" ] && same_content "$CONFIG" "$newest"; then
    echo "Config unchanged since the backup $newest; no new backup."
    CONFIG_BACKUP=$newest
    return 0
  fi
  name="$CONFIG.backup-$STAMP" n=1
  while [ -e "$name" ] || [ -L "$name" ]; do name="$CONFIG.backup-$STAMP-$((n++))"; done
  cp -a "$CONFIG" "$name"
  echo "Backed up the config to $name"
  CONFIG_BACKUP=$name
}
# The backup that holds the config as it was before this run, if any.
CONFIG_BACKUP=""

if $UNCHANGED; then
  echo "Unchanged rerun: the installed binary, web assets, session script and units match this bundle. Nothing was deployed or backed up, and no service needs a restart."
  remove_obsolete_autologin
  if $AUTOLOGIN_REMOVED; then
    service_step "reloading systemd units" systemctl daemon-reload
  fi
else
  backup_config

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

  # TLS certificates (self-signed, for local use only). An existing directory
  # and pair keep their owner and mode.
  [ -d "$CERT_DIR" ] || install -d -m 0700 "$CERT_DIR"
  if $GENERATE_TLS; then
    echo "Generating a self-signed TLS pair in $CERT_DIR…"
    openssl req -x509 -newkey rsa:4096 -keyout "$TLS_KEY" -out "$TLS_CERT" \
        -days 365 -nodes -subj "/CN=kioskctl" 2>/dev/null
    chown -R root:kiosk "$CERT_DIR"
  else
    echo "Keeping the existing TLS pair in $CERT_DIR."
    # An expired pair is still kept: replacing it would change a fingerprint
    # the Operator may have pinned. Warn and carry on (#13). A certificate that
    # cannot be read is reported after the restart, with the fingerprint.
    if ! openssl x509 -noout -checkend 0 -in "$TLS_CERT" >/dev/null 2>&1 \
       && tls_not_after=$(openssl x509 -noout -enddate -in "$TLS_CERT" 2>/dev/null); then
      echo "Warning: the existing TLS certificate $TLS_CERT expired on ${tls_not_after#notAfter=}. It and $TLS_KEY are kept unchanged and the installer continues, but browsers and clients that check its dates may refuse it. To replace it, see \"Replacing an expired TLS certificate\" in docs/INSTALLATION.md." >&2
    fi
  fi

  # Bring the config to this release's schema, for example a plain-HTTP
  # schema-12 config to schema 13 (#13). admin.host, admin.port and the Admin
  # Token keep their values. backup_config above kept the original. This
  # binary already accepted the config before anything changed, so this
  # normally fails only on a write error; the file is replaced atomically.
  if ! migrated=$(/usr/local/bin/kioskctl --config "$CONFIG" migrate-config); then
    $LEGACY_MIGRATION && abort_migration "migrating $CONFIG to the current schema failed." "$MIGRATION_STATE"
    echo "Error: migrating $CONFIG to the current schema failed." >&2
    echo "State: $CONFIG is unchanged. The new binary, web assets and session script are deployed; the systemd units are not updated and no service was restarted, so the running Agent is still the previous release. If it restarts before you recover, it runs this release, which serves the Management API over HTTPS only and still reads $CONFIG as it is." >&2
    echo "Recover: fix the cause (see the error above), then rerun this installer. To return to the previous release instead, run scripts/rollback-0.6.sh with the snapshot you saved before this Upgrade." >&2
    exit 1
  fi
  echo "$migrated"
  # A Legacy Account migration has no rollback (docs/INSTALLATION.md).
  if [[ $migrated == Migrated\ * && -n $CONFIG_BACKUP ]] && ! $LEGACY_MIGRATION; then
    echo "Releases before this schema reject the migrated config. To roll back to one with scripts/rollback-0.6.sh, first restore its config: sudo cp -a $CONFIG_BACKUP $CONFIG"
  fi

  echo "Verifying config..."
  /usr/local/bin/kioskctl --config "$CONFIG" check-config

  # --- Systemd units ---
  install -m 0644 "$SOURCE_DIR/systemd/kioskctl-agent.service" "$SOURCE_DIR/systemd/kioskctl-browser.service" /etc/systemd/system/
  remove_obsolete_autologin
  trap - ERR
  service_step "reloading systemd units" systemctl daemon-reload

  if $UPGRADE; then
    # Restart the Agent with the new files; restart the Browser only if it is
    # running, so the enabled/disabled choice is kept.
    service_step "enabling the Agent" systemctl enable kioskctl-agent.service
    service_step "restarting the Agent" systemctl restart kioskctl-agent.service
    service_step "restarting the running Browser" systemctl try-restart kioskctl-browser.service
  else
    service_step "starting the Agent" systemctl enable --now kioskctl-agent.service
  fi
fi

# The Operator pins the self-signed certificate by this fingerprint. The Agent
# prints the same value to its journal when it starts.
if TLS_FINGERPRINT=$(openssl x509 -noout -fingerprint -sha256 -in "$TLS_CERT" 2>/dev/null); then
  echo "TLS certificate SHA-256 fingerprint (pin this in your browser or client): ${TLS_FINGERPRINT#*=}"
else
  echo "Warning: $TLS_CERT is not a readable PEM certificate. The Agent serves the Management API over HTTPS only and will not start until $TLS_CERT and $TLS_KEY are a valid pair." >&2
fi

# Xwayland is optional: the Browser runs as a native Wayland client.
if ! command -v Xwayland >/dev/null 2>&1; then
  echo "Warning: Xwayland is not installed. Cage logs a harmless Xwayland error, and X11-only Launcher Apps cannot start. Install it with: sudo pacman -S xorg-xwayland" >&2
fi

# --- Browser activation ---
if $ACTIVATE; then
  echo "Starting SeatD, enabling kiosk mode and starting the Browser…"
  # The Session needs SeatD for the seat. Start it first, and leave kiosk mode
  # and the Browser as they are if it does not come up.
  if ! systemctl enable --now seatd.service; then
    echo "Error: starting SeatD failed: systemctl enable --now seatd.service" >&2
    echo "Kiosk mode and the Browser were left as they were: kioskctl enable did not run and kioskctl-browser.service was not enabled or started." >&2
    report_deployed_state
    echo "Recover: check 'systemctl status seatd.service' and 'journalctl -b -u seatd.service', fix the cause, then rerun this installer with --activate." >&2
    report_restart_units
    exit 1
  fi
  service_step "enabling kiosk mode" /usr/local/bin/kioskctl --config "$CONFIG" enable
  service_step "starting the Browser" systemctl enable --now kioskctl-browser.service
elif $FRESH_INSTALL; then
  echo "The Browser is not started: kiosk mode is off until you configure and enable it."
  echo "To activate: sudo kioskctl enable && sudo systemctl enable --now kioskctl-browser.service"
else
  echo "Kept the existing Browser activation state."
  # A migration stopped the Browser; start it again with the new units.
  if [[ " ${RESTART_UNITS[*]} " == *" kioskctl-browser.service "* ]]; then
    service_step "restarting the Browser" systemctl start kioskctl-browser.service
  fi
fi

echo "kioskctl installed."
