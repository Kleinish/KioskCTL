#!/bin/bash
# Roll a KioskCTL 0.6 deployment back to a snapshot taken before an Upgrade.
#
#   sudo scripts/rollback-0.6.sh --save DIR   save the installed deployment in the new directory DIR
#   sudo scripts/rollback-0.6.sh DIR          restore the deployment saved in DIR
#
# A snapshot holds the files install.sh deploys, at their paths below DIR:
# usr/local/bin/kioskctl, opt/kioskctl/web/{index.html,app.js,style.css},
# opt/kioskctl/scripts/kioskctl-session and
# etc/systemd/system/kioskctl-{agent,browser}.service, plus a SHA256SUMS
# manifest that lists exactly those files. The config, TLS pair, data and
# accounts are not part of a snapshot, and a rollback leaves them as they are.
#
# A rollback copies the snapshot into a private staging directory and checks
# that copy (manifest, checksums, binary, current config) before it stops or
# changes anything, so the snapshot cannot change between check and restore.
# It then stops the KioskCTL units, keeps the replaced deployment as a snapshot
# in /opt/kioskctl.replaced-<timestamp>, restores the files, runs
# daemon-reload and starts the units that were running before.
set -euo pipefail
umask 022  # directories that install -D recreates must be readable by kiosk

FILES=(
  usr/local/bin/kioskctl
  opt/kioskctl/web/index.html opt/kioskctl/web/app.js opt/kioskctl/web/style.css
  opt/kioskctl/scripts/kioskctl-session
  etc/systemd/system/kioskctl-agent.service etc/systemd/system/kioskctl-browser.service
)
UNITS=(kioskctl-agent.service kioskctl-browser.service)
CONFIG=/etc/kioskctl/config.yaml

mode_of() {
  case $1 in
    usr/local/bin/kioskctl|opt/kioskctl/scripts/kioskctl-session) echo 0755 ;;
    *) echo 0644 ;;
  esac
}
exists() { [ -e "$1" ] || [ -L "$1" ]; }
usage() {
  echo "Usage: sudo $0 --save DIR   before an Upgrade: save the installed deployment in DIR" >&2
  echo "       sudo $0 DIR          roll back to the deployment saved in DIR" >&2
}
usage_error() { echo "Error: $*. Nothing was changed." >&2; usage; exit 2; }
invalid() { echo "Error: $*. Nothing was changed." >&2; exit 1; }
diagnose_hint() {
  local unit journal=()
  for unit in "${UNITS[@]}"; do journal+=(-u "$unit"); done
  echo "check 'systemctl status ${UNITS[*]}' and 'journalctl -b ${journal[*]}'"
}

# deployment_complete — every deployed file is installed as a regular file.
deployment_complete() {
  local file
  for file in "${FILES[@]}"; do
    if [ ! -f "/$file" ] || [ -L "/$file" ]; then missing_file=/$file; return 1; fi
  done
}
# save_snapshot DEST — copy the installed deployment into DEST, which must not
# exist yet. On failure DEST is removed again.
save_snapshot() {
  local dest=$1 file
  mkdir -m 0700 -- "$dest" || return 1
  for file in "${FILES[@]}"; do
    if ! install -D -m "$(mode_of "$file")" "/$file" "$dest/$file"; then rm -rf -- "$dest"; return 1; fi
  done
  if ! (cd -- "$dest" && sha256sum -- "${FILES[@]}" > SHA256SUMS); then rm -rf -- "$dest"; return 1; fi
}

# --- Save ----------------------------------------------------------------------
if [ "${1:-}" = --save ]; then
  [ $# -eq 2 ] && [ -n "$2" ] || usage_error "--save needs exactly one directory"
  case $2 in -*) usage_error "--save needs a directory, not the option '$2'" ;; esac
  if [ "$(id -u)" -ne 0 ]; then invalid "run as root: sudo $0 --save $2"; fi
  dest=$2
  while [ "$dest" != "${dest%/}" ] && [ "$dest" != / ]; do dest=${dest%/}; done
  if exists "$dest"; then invalid "$dest already exists; choose a new directory"; fi
  case $dest in
    */*) parent=${dest%/*} parent=${parent:-/} ;;
    *) parent=. ;;
  esac
  [ -d "$parent" ] || invalid "the directory $parent does not exist"
  deployment_complete || invalid "the installed deployment is incomplete ($missing_file is missing or not a regular file), so there is nothing to save"
  save_snapshot "$dest" || { echo "Error: could not write the snapshot to $dest." >&2; exit 1; }
  echo "Saved the installed deployment to $dest."
  echo "To roll back to it after an Upgrade: sudo $0 $dest"
  exit 0
fi

# --- Arguments and preconditions ----------------------------------------------------
for arg do
  case $arg in
    -h|--help) usage; exit 0 ;;
    --save) usage_error "--save must be the first argument" ;;
    -*) usage_error "unknown option '$arg'" ;;
  esac
done
case $# in
  0) usage_error "no snapshot directory given" ;;
  1) ;;
  *) usage_error "expected one snapshot directory, got $# arguments" ;;
esac
if [ "$(id -u)" -ne 0 ]; then invalid "run as root: sudo $0 $1"; fi
if ! id kiosk >/dev/null 2>&1; then
  invalid "there is no 'kiosk' account (the Kiosk Account). A snapshot restores a deployment made by install.sh, whose units run as kiosk; run install.sh first"
fi

# --- Validate the snapshot before anything is stopped or changed ---------------
[ -d "$1" ] || invalid "$1 is not a directory"
SNAP=$(cd -P -- "$1" && pwd)
[ "$SNAP" != / ] || invalid "$1 is the installed deployment itself, not a snapshot"
[ -f "$SNAP/SHA256SUMS" ] && [ ! -L "$SNAP/SHA256SUMS" ] \
  || invalid "$SNAP has no SHA256SUMS, so it is not a snapshot made with '$0 --save'"

declare -A listed=()
while IFS= read -r line || [ -n "$line" ]; do
  [[ $line =~ ^[0-9a-f]{64}\ [\ *](.+)$ ]] || invalid "$SNAP/SHA256SUMS has a malformed line: $line"
  path=${BASH_REMATCH[1]} known=false
  for file in "${FILES[@]}"; do [ "$file" != "$path" ] || known=true; done
  $known || invalid "$SNAP/SHA256SUMS lists '$path', which is not part of a KioskCTL deployment"
  [ -z "${listed[$path]:-}" ] || invalid "$SNAP/SHA256SUMS lists '$path' more than once"
  listed[$path]=1
done < "$SNAP/SHA256SUMS"

for file in "${FILES[@]}"; do
  [ -n "${listed[$file]:-}" ] || invalid "$SNAP is incomplete: SHA256SUMS does not list $file"
  IFS=/ read -ra parts <<< "$file"
  path=$SNAP
  for part in "${parts[@]}"; do
    path=$path/$part
    if [ -L "$path" ]; then invalid "$SNAP/$file passes through the symlink $path; a snapshot holds regular files only"; fi
  done
  [ -f "$SNAP/$file" ] || invalid "$SNAP/$file is missing or not a regular file"
  if [ "$SNAP/$file" -ef "/$file" ]; then invalid "$SNAP/$file is the installed deployment itself, not a snapshot"; fi
done

# Everything below checks and restores a private copy, not the snapshot itself.
STAGE=$(mktemp -d)
trap 'rm -rf -- "$STAGE"' EXIT
for file in SHA256SUMS "${FILES[@]}"; do
  case $file in */*) mkdir -p -- "$STAGE/${file%/*}" ;; esac
  cp -P --preserve=mode -- "$SNAP/$file" "$STAGE/$file" || invalid "could not read $SNAP/$file"
  if [ ! -f "$STAGE/$file" ] || [ -L "$STAGE/$file" ]; then invalid "$SNAP/$file changed while it was read"; fi
done
if ! (cd -- "$STAGE" && sha256sum --quiet --strict -c SHA256SUMS); then
  invalid "a file in $SNAP does not match its checksum in SHA256SUMS"
fi

bin=$STAGE/usr/local/bin/kioskctl
[ -x "$bin" ] || invalid "$SNAP/usr/local/bin/kioskctl is not executable"
"$bin" --version >/dev/null 2>&1 \
  || invalid "$SNAP/usr/local/bin/kioskctl does not run ('--version' failed; it runs from a copy in ${STAGE%/*}, so if that is mounted noexec, set TMPDIR to another root-only directory)"
if [ -f "$CONFIG" ] && ! "$bin" --config "$CONFIG" check-config >/dev/null 2>&1; then
  invalid "the saved kioskctl rejects $CONFIG. Restore the $CONFIG.backup-<timestamp> that matches that release first, then rerun"
fi

# --- Stop the running units --------------------------------------------------------
running=() stop_units=()
for unit in "${UNITS[@]}"; do
  state=$(systemctl is-active "$unit") || :
  case $state in
    inactive) ;;
    active|activating|reloading) running+=("$unit") stop_units+=("$unit") ;;
    *) stop_units+=("$unit") ;;
  esac
done
restart_hint() {
  if ((${#running[@]})); then echo "To run the current deployment again: sudo systemctl start ${running[*]}" >&2; fi
}
if ((${#stop_units[@]})); then
  echo "Stopping ${stop_units[*]}…"
  if ! systemctl stop "${stop_units[@]}"; then
    echo "Error: 'systemctl stop ${stop_units[*]}' failed. No file was changed; some units may be stopped. Recover: $(diagnose_hint)." >&2
    restart_hint
    exit 1
  fi
fi
for unit in "${UNITS[@]}"; do
  state=$(systemctl is-active "$unit") || :
  case $state in
    inactive|failed) ;;
    *)
      echo "Error: $unit is '${state:-unknown}' after the stop. No file was changed. Recover: $(diagnose_hint)." >&2
      restart_hint
      exit 1 ;;
  esac
done

# --- Keep the replaced deployment, then restore --------------------------------
replaced=""
if deployment_complete; then
  stamp=$(date +%Y%m%d-%H%M%S)
  replaced=/opt/kioskctl.replaced-$stamp n=1
  while exists "$replaced"; do replaced=/opt/kioskctl.replaced-$stamp-$((n++)); done
  if ! save_snapshot "$replaced"; then
    echo "Error: could not save the replaced deployment to $replaced. No file was changed; the units are stopped." >&2
    restart_hint
    exit 1
  fi
  echo "Saved the replaced deployment to $replaced."
else
  echo "Warning: the installed deployment is incomplete ($missing_file is missing), so no copy of it was kept." >&2
fi

for file in "${FILES[@]}"; do
  if ! install -D -m "$(mode_of "$file")" -o root -g root "$STAGE/$file" "/$file"; then
    echo "Error: restoring /$file failed. State: the units are stopped and the files are only partly restored." >&2
    echo "Recover: fix the cause, then rerun 'sudo $0 $SNAP'.${replaced:+ The replaced deployment is in $replaced.}" >&2
    exit 1
  fi
done
echo "Restored the deployment saved in $SNAP."

if ! systemctl daemon-reload; then
  echo "Error: 'systemctl daemon-reload' failed. State: the files are restored from $SNAP; the units are stopped." >&2
  echo "Recover: run 'sudo systemctl daemon-reload'${running[*]:+, then 'sudo systemctl start ${running[*]}'}." >&2
  exit 1
fi
if ((${#running[@]})); then
  echo "Starting ${running[*]}…"
  if ! systemctl start "${running[@]}"; then
    echo "Error: 'systemctl start ${running[*]}' failed. State: the files are restored from $SNAP and systemd is reloaded; ${running[*]} may not be running." >&2
    echo "Recover: $(diagnose_hint), fix the cause, then run 'sudo systemctl start ${running[*]}'.${replaced:+ To return to the replaced deployment: sudo $0 $replaced}" >&2
    exit 1
  fi
fi

echo "Rolled back to $SNAP. The config, TLS pair, data and accounts were not changed."
if [ -n "$replaced" ]; then
  echo "To return to the replaced deployment: sudo $0 $replaced"
fi
