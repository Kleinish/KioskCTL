#!/bin/bash
# Uninstaller for KioskCTL. It ships in the release directory and in the
# release supporting-files tarball as scripts/uninstall.sh; uninstall.sh at the
# top of a release directory runs this file.
#
# Removes what install.sh deploys: /usr/local/bin/kioskctl, the web assets and
# session script under /opt/kioskctl, and the kioskctl-agent and
# kioskctl-browser units (stopped and disabled first). Keeps /etc/kioskctl
# (config, TLS pair, config backups), /var/lib/kioskctl (data), the Kiosk
# Account (kiosk) with its home /var/lib/kiosk, rollback snapshots, and
# installed packages. No other file
# or service is touched.
set -euo pipefail

usage() { echo "Usage: sudo $0" >&2; }
if (($#)); then
  case $1 in
    -h|--help) usage; exit 0 ;;
  esac
  echo "Error: unexpected argument '$1'. Nothing was changed." >&2
  usage
  exit 2
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "Error: run as root: sudo $0. Nothing was changed." >&2
  exit 1
fi

TARGET=/opt/kioskctl
UNITS=(kioskctl-agent.service kioskctl-browser.service)
FILES=(
  /usr/local/bin/kioskctl
  "$TARGET/web/index.html" "$TARGET/web/app.js" "$TARGET/web/style.css"
  "$TARGET/scripts/kioskctl-session"
  /etc/systemd/system/kioskctl-agent.service /etc/systemd/system/kioskctl-browser.service
)
exists() { [ -e "$1" ] || [ -L "$1" ]; }

installed_units=()
for unit in "${UNITS[@]}"; do
  if exists "/etc/systemd/system/$unit"; then installed_units+=("$unit"); fi
done
if ((${#installed_units[@]})); then
  echo "Stopping and disabling ${installed_units[*]}…"
  if ! systemctl disable --now "${installed_units[@]}"; then
    echo "Error: 'systemctl disable --now ${installed_units[*]}' failed. No file was removed. Check 'systemctl status ${UNITS[*]}', fix the cause, then rerun this script." >&2
    exit 1
  fi
fi
# No file is removed while a KioskCTL unit still runs.
for unit in "${UNITS[@]}"; do
  state=$(systemctl is-active "$unit") || :
  case $state in
    inactive|failed) ;;
    *)
      echo "Error: $unit is '${state:-unknown}' after the stop. No file was removed. Stop it with 'sudo systemctl stop $unit', then rerun this script." >&2
      exit 1 ;;
  esac
done

removed=()
for file in "${FILES[@]}"; do
  if exists "$file"; then
    if ! rm -f -- "$file"; then
      echo "Error: could not remove $file. State: the KioskCTL units are stopped and disabled; ${removed[*]:-no file} was removed before this one. Fix the cause, then rerun this script." >&2
      exit 1
    fi
    removed+=("$file")
  fi
done
# The directories go only when nothing else is left in them.
for dir in "$TARGET/web" "$TARGET/scripts" "$TARGET"; do
  if [ -d "$dir" ] && [ ! -L "$dir" ]; then rmdir --ignore-fail-on-non-empty -- "$dir"; fi
done

if ((${#installed_units[@]})); then
  if ! systemctl daemon-reload; then
    echo "Error: 'systemctl daemon-reload' failed after the KioskCTL files were removed. Run 'sudo systemctl daemon-reload'." >&2
    exit 1
  fi
fi

if ((${#removed[@]})); then
  echo "Removed:"
  printf '  %s\n' "${removed[@]}"
else
  echo "KioskCTL is not installed; nothing to remove."
fi
if [ -d "$TARGET" ]; then
  echo "Kept $TARGET: it contains files that install.sh did not deploy."
fi
for snapshot in "$TARGET".replaced-*; do
  if [ -d "$snapshot" ]; then echo "Kept the rollback snapshot $snapshot (made by scripts/rollback-0.6.sh)."; fi
done
echo "Kept /etc/kioskctl (config, TLS pair, config backups), /var/lib/kioskctl (data), the Kiosk Account (kiosk) and its home /var/lib/kiosk, and installed packages."
