#!/bin/bash
# Requires Linux, bubblewrap with user namespaces, Bash, tar and GNU coreutils.
# Runs the packaged maintenance commands (uninstall.sh, scripts/uninstall.sh and
# scripts/rollback-0.6.sh) from a staged release bundle against disposable fake
# roots that the current installer produced. No host PATH, no network, no host
# state: every system command is the recording stub in tests/install-harness.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'echo "Harness failed at line $LINENO" >&2; cat "$work"/{output,calls} >&2 || :' ERR

# Only the dynamic loader, libraries and explicitly selected tools are visible.
mounts=()
for dir in /lib /lib64 /usr/lib /usr/lib64; do
  [[ ! -d $dir ]] || mounts+=(--ro-bind "$dir" "$dir")
done
for cmd in bash cat cp date mkdir mktemp mv rm rmdir sed sha256sum; do mounts+=(--ro-bind "$(type -P "$cmd")" "/bin/$cmd"); done
for cmd in id getent install; do mounts+=(--ro-bind "$(type -P "$cmd")" "/helpers/$cmd"); done
stub="$PWD/tests/install-harness/stub.sh"
for cmd in id getent install groupadd useradd groupmod usermod systemctl loginctl openssl chown pacman Xwayland; do
  mounts+=(--ro-bind "$stub" "/bin/$cmd")
done
printf '%s\n' 'command_not_found_handle() { echo "UNSTUBBED $*" >> /calls; return 127; }' > "$work/bash-env"

# --- Staged release bundles -----------------------------------------------
# A: the release directory from docs/BUILDING.md, with the binary beside install.sh.
bundle_a="$work/bundle-a"
mkdir "$bundle_a"
cp -a install.sh uninstall.sh systemd scripts web examples docs README.md LICENSE CHANGELOG.md "$bundle_a/"
install -m 0755 "$stub" "$bundle_a/kioskctl"
# B: a newer release; the binary, a web asset, the session script and a unit differ.
bundle_b="$work/bundle-b"
cp -a "$bundle_a" "$bundle_b"
printf '# release B\n' >> "$bundle_b/kioskctl"
printf '// release B\n' >> "$bundle_b/web/app.js"
printf '# release B\n' >> "$bundle_b/scripts/kioskctl-session"
printf '# release B\n' >> "$bundle_b/systemd/kioskctl-agent.service"
# The supporting-files tarball exactly as .github/workflows/release.yml packs it
# (no uninstall.sh at the top level).
tar -czf "$work/files.tar.gz" examples systemd web scripts
tarball="$work/tarball"
mkdir "$tarball"
tar -xzf "$work/files.tar.gz" -C "$tarball"
: > "$work/calls"

# What install.sh deploys: installed path -> path in a bundle.
deployed=(/usr/local/bin/kioskctl /opt/kioskctl/web/index.html /opt/kioskctl/web/app.js
  /opt/kioskctl/web/style.css /opt/kioskctl/scripts/kioskctl-session
  /etc/systemd/system/kioskctl-agent.service /etc/systemd/system/kioskctl-browser.service)
bundle_path() {
  case $1 in
    /usr/local/bin/kioskctl) echo kioskctl ;;
    /opt/kioskctl/*) echo "${1#/opt/kioskctl/}" ;;
    /etc/systemd/system/*) echo "systemd/${1##*/}" ;;
  esac
}
mode_of() { case $1 in */kioskctl|*/kioskctl-session) echo 755 ;; *) echo 644 ;; esac; }

# Per-scenario knobs: the bundle mounted at /src, the uid, extra bwrap options.
reset_knobs() { source_dir=$bundle_a uid=0 bwrap_extra=(); }
reset_knobs
sandbox() {
  bwrap --unshare-all --die-with-parent --uid "$uid" --gid "$uid" --clearenv --setenv PATH /bin \
    --setenv BASH_ENV /bash-env --setenv KIOSKCTL_BINARY /src/kioskctl \
    --bind "$root" / --bind "$work/calls" /calls --bind "$owners" /owners --dev /dev \
    --dir /usr/local/bin --tmpfs /tmp --ro-bind "$source_dir" /src \
    --ro-bind "$work/bash-env" /bash-env "${mounts[@]}" "${bwrap_extra[@]}" \
    "$@"
}
run() {  # COMMAND... — output in $work/output, exit code in $status
  : > "$work/calls"
  status=0
  sandbox "$@" > "$work/output" 2>&1 || status=$?
  if grep -q '^UNSTUBBED ' "$work/calls"; then cat "$work/calls" "$work/output" >&2; exit 1; fi
}
# The commands run as an operator runs them: executed directly, not through bash.
uninstall() { run /src/uninstall.sh "$@"; }
rollback() { run /src/scripts/rollback-0.6.sh "$@"; }
fail() { echo "FAIL: $*" >&2; cat "$work/output" >&2; exit 1; }
expect_status() { [[ $status == "$1" ]] || fail "$2: exited $status, expected $1"; }
expect_output() { grep -qF -- "$1" "$work/output" || fail "output lacks: $1"; }
assert_call_order() {
  local expected line
  for expected do
    while IFS= read -r line; do [[ $line != "$expected" ]] || continue 2; done
    echo "Missing or out of order: $expected" >&2; return 1
  done
} < "$work/calls"
refute_call() {
  if grep -E "$1" "$work/calls"; then fail "unexpected call matching: $1"; fi
}
owner_of() {  # last install/chown record for the path; the scripts run as root
  local spec recursive dest result=root:root
  while read -r spec recursive dest; do
    if [[ $dest == "$1" || ($recursive == -R && $1 == "$dest"/*) ]]; then result=$spec; fi
  done < "$owners"
  echo "$result"
}
unit_state() {
  local unit state result=inactive
  while read -r unit state; do [[ $unit != "$1" ]] || result=$state; done < "$root/systemd-state"
  echo "$result"
}
# assert_release DIR ROOT-PREFIX — every deployed file under the prefix matches bundle DIR.
assert_release() {
  local path
  for path in "${deployed[@]}"; do
    [[ -f $2$path && ! -L $2$path ]] || fail "$2$path missing"
    cmp -s "$1/$(bundle_path "$path")" "$2$path" || fail "$2$path is not the file from ${1##*/}"
  done
}
assert_installed() {  # DIR — the live deployment is release DIR, root-owned with the installer's modes
  local path
  assert_release "$1" "$root"
  for path in "${deployed[@]}"; do
    [[ $(stat -c %a "$root$path") == "$(mode_of "$path")" ]] || fail "$path has mode $(stat -c %a "$root$path")"
    [[ $(owner_of "$path") == root:root ]] || fail "$path owned by $(owner_of "$path")"
  done
}

# Host content the maintenance commands must never touch: an unrelated enabled
# service, an operator unit and tool that share the kioskctl- prefix, another
# application under /opt, and the historical tty1 drop-in (its cleanup is #52).
seed_host() {
  local sys="$root/etc/systemd/system"
  mkdir -p "$sys/multi-user.target.wants" "$sys/getty@tty1.service.d" "$root/usr/local/bin" \
    "$root/opt/other-app" "$root/var/lib/other"
  printf '[Service]\nExecStart=/usr/local/bin/other-tool\n' > "$sys/other.service"
  printf '[Service]\nExecStart=/usr/local/bin/kioskctl-helper\n' > "$sys/kioskctl-custom.service"
  ln -s ../other.service "$sys/multi-user.target.wants/other.service"
  printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --autologin kiosk --noclear %%I $TERM\n' \
    > "$sys/getty@tty1.service.d/kioskctl-autologin.conf"
  printf '#!/bin/sh\n' > "$root/usr/local/bin/other-tool"
  printf '#!/bin/sh\n' > "$root/usr/local/bin/kioskctl-helper"
  chmod 0755 "$root/usr/local/bin/other-tool" "$root/usr/local/bin/kioskctl-helper"
  printf 'other data\n' > "$root/opt/other-app/data"
  printf 'other state\n' > "$root/var/lib/other/state"
  printf 'other.service active\nkioskctl-custom.service active\n' > "$root/systemd-state"
}
new_root() {
  root="$work/$1" owners="$work/$1.owners"
  mkdir -p "$root/etc"
  : > "$owners"
  printf 'root:x:0:0::/root:/bin/bash\n' > "$root/etc/passwd"
  printf 'root:x:0:\n' > "$root/etc/group"
  seed_host
  reset_knobs
}
use_root() { root="$work/$1" owners="$work/$1.owners"; reset_knobs; }
# install_fixture NAME [install.sh ARGS] — a host the current installer set up from bundle A.
install_fixture() {
  new_root "$1"
  shift
  run /bin/bash /src/install.sh "$@"
  expect_status 0 "fixture install"
  assert_installed "$bundle_a"
  printf 'operator data\n' > "$root/var/lib/kioskctl/screensaver/photo.jpg"
}
snapshot() {
  sandbox /bin/bash -c :  # materialize mount points before the snapshot
  rm -rf "$work/before" "$work/before.owners"
  cp -a "$root" "$work/before"
  cp -a "$owners" "$work/before.owners"
}
# Nothing changed: same tree, no new ownership records, and only read-only calls.
readonly_calls='^id( -u| [a-z]+)?$|^getent |^kioskctl (--version|--config /etc/kioskctl/config.yaml check-config)$'
assert_unchanged() {
  diff -r --no-dereference "$work/before" "$root" || fail "fake root changed"
  cmp -s "$work/before.owners" "$owners" || fail "ownership records changed"
  if grep -Ev "$readonly_calls" "$work/calls"; then fail 'mutating or service call before validation finished'; fi
}
# The tree equals the snapshot minus the deployed files and the directories the
# uninstaller may remove when empty. Unit state is compared separately.
assert_only_deployment_removed() {
  local path dir
  rm -rf "$work/expected"
  cp -a "$work/before" "$work/expected"
  for path in "${deployed[@]}"; do rm -f "$work/expected$path"; done
  for dir in /opt/kioskctl/web /opt/kioskctl/scripts /opt/kioskctl; do
    rmdir --ignore-fail-on-non-empty "$work/expected$dir"
  done
  cp "$root/systemd-state" "$work/expected/systemd-state"
  diff -r --no-dereference "$work/expected" "$root" || fail "uninstall changed more than the deployment"
  cmp -s "$work/before.owners" "$owners" || fail "uninstall recorded an ownership change"
}

# --- Uninstall ---------------------------------------------------------------
install_fixture uninstall --activate
# Installed packages: a pacman database entry for every package install.sh asked for.
mapfile -t packages < <(sed -n 's/^pacman //p' "$work/calls" | tr ' ' '\n' | grep -v '^-' | sort -u)
((${#packages[@]})) || fail 'fixture install asked pacman for no packages'
for pkg in "${packages[@]}"; do
  mkdir -p "$root/var/lib/pacman/local/$pkg-1.0-1"
  printf '%%NAME%%\n%s\n' "$pkg" > "$root/var/lib/pacman/local/$pkg-1.0-1/desc"
done
# An Upgrade makes the installer back up the config, as on a real Kiosk.
source_dir=$bundle_b
run /bin/bash /src/install.sh
expect_status 0 'upgrade before uninstall'
reset_knobs
config_backups=("$root"/etc/kioskctl/config.yaml.backup-*)
[[ -f ${config_backups[0]} ]] || fail 'fixture has no config backup'
# The Kiosk Account's home, created by useradd, with per-user settings in it.
[[ -d $root/var/lib/kiosk && $(owner_of /var/lib/kiosk) == kiosk:kiosk ]] || fail 'fixture has no kiosk home'
mkdir -p "$root/var/lib/kiosk/.local/state/wireplumber"
printf 'default.audio.sink=hdmi\n' > "$root/var/lib/kiosk/.local/state/wireplumber/default-nodes"
[[ $(unit_state kioskctl-browser.service) == active ]] || fail 'fixture Browser not active'
snapshot
uninstall
expect_status 0 'uninstall.sh at the bundle root'
assert_only_deployment_removed
[[ ! -e $root/opt/kioskctl ]] || fail '/opt/kioskctl left behind although it was empty'
[[ -d $root/opt/other-app ]] || fail '/opt removed with /opt/kioskctl'
echo 'PASS uninstall.sh from the release bundle removes exactly the binary, web assets, session script and units'

for path in /etc/kioskctl/config.yaml /etc/kioskctl/tls/server.crt /etc/kioskctl/tls/server.key \
  /var/lib/kioskctl/screensaver/photo.jpg /var/lib/kioskctl/chromium; do
  [[ -e $root$path ]] || fail "$path was removed"
done
grep -q '^kiosk:' "$root/etc/passwd" || fail 'kiosk account removed'
expect_output 'Kept /etc/kioskctl'
echo 'PASS uninstall keeps the config, TLS pair, data and the kiosk account, and says so'

for backup in "${config_backups[@]}"; do
  cmp -s "$work/before${backup#"$root"}" "$backup" || fail "config backup ${backup#"$root"} removed or changed"
done
echo 'PASS uninstall keeps the config backups in /etc/kioskctl/config.yaml.backup-*'

[[ -d $root/var/lib/kiosk && $(stat -c %a "$root/var/lib/kiosk") == 700 ]] || fail '/var/lib/kiosk removed or its mode changed'
[[ $(owner_of /var/lib/kiosk) == kiosk:kiosk ]] || fail '/var/lib/kiosk no longer owned by kiosk'
[[ $(< "$root/var/lib/kiosk/.local/state/wireplumber/default-nodes") == default.audio.sink=hdmi ]] \
  || fail 'settings in the kiosk home removed or changed'
grep -q '^kiosk:x:803:804::/var/lib/kiosk:' "$root/etc/passwd" || fail 'kiosk account home changed'
expect_output 'its home /var/lib/kiosk'
echo 'PASS uninstall keeps the Kiosk Account home /var/lib/kiosk with its settings'

for pkg in "${packages[@]}"; do
  [[ -f $root/var/lib/pacman/local/$pkg-1.0-1/desc ]] || fail "package $pkg removed"
done
# Any other package manager is not on PATH, so the UNSTUBBED guard in run() catches it.
refute_call '^pacman'
expect_output 'installed packages'
echo "PASS uninstall keeps the ${#packages[@]} installed packages and makes no package-manager call"

assert_call_order 'systemctl disable --now kioskctl-agent.service kioskctl-browser.service' \
  'systemctl is-active kioskctl-agent.service' 'systemctl is-active kioskctl-browser.service' \
  'systemctl daemon-reload'
if grep '^systemctl' "$work/calls" | grep -Ev '^systemctl (disable --now kioskctl-agent\.service kioskctl-browser\.service|is-active kioskctl-(agent|browser)\.service|daemon-reload)$'; then
  fail 'uninstall touched another unit'
fi
[[ $(unit_state kioskctl-agent.service) == inactive && $(unit_state kioskctl-browser.service) == inactive ]] \
  || fail 'KioskCTL units still active'
[[ $(unit_state other.service) == active && $(unit_state kioskctl-custom.service) == active ]] \
  || fail 'an unrelated service was stopped'
echo 'PASS uninstall stops and disables only the two KioskCTL units, then reloads systemd'

snapshot
uninstall
expect_status 0 'uninstall rerun'
expect_output 'not installed'
diff -r --no-dereference "$work/before" "$root" || fail 'uninstall rerun changed the root'
refute_call '^systemctl (disable|stop|daemon-reload)'
echo 'PASS a second uninstall is a no-op that exits 0'

# The tarball the release workflow uploads has scripts/ but no top-level
# uninstall.sh. Operator files under /opt/kioskctl (and a 0.6.0 leftover) stay.
install_fixture uninstall-tarball
printf 'operator css\n' > "$root/opt/kioskctl/web/custom.css"
printf 'old\n' > "$root/opt/kioskctl/scripts/uninstall.sh"
source_dir=$tarball
snapshot
run /src/scripts/uninstall.sh
expect_status 0 'scripts/uninstall.sh from the release tarball'
assert_only_deployment_removed
[[ -f $root/opt/kioskctl/web/custom.css && -f $root/opt/kioskctl/scripts/uninstall.sh ]] || fail 'operator files removed'
expect_output 'Kept /opt/kioskctl'
echo 'PASS scripts/uninstall.sh works from the release tarball and keeps operator files under /opt/kioskctl'

# Validation and service failures leave every file in place.
install_fixture uninstall-invalid --activate
for args in '--purge' 'extra args'; do
  snapshot
  # shellcheck disable=SC2086 # split the argument list on purpose
  uninstall $args
  expect_status 2 "uninstall $args"
  expect_output 'Nothing was changed'
  assert_unchanged
done
uid=1000
snapshot
uninstall
expect_status 1 'uninstall as non-root'
expect_output 'run as root'
assert_unchanged
echo 'PASS uninstall rejects unknown arguments and non-root callers before any change'

for fixture in systemctl-stop-fails systemctl-stop-leaves-active; do
  use_root uninstall-invalid
  mkdir -p "$root/fixture"
  : > "$root/fixture/$fixture"
  snapshot
  uninstall
  expect_status 1 "uninstall with $fixture"
  expect_output 'No file was removed'
  diff -r --no-dereference "$work/before" "$root" || fail "$fixture: files changed"
  refute_call '^systemctl daemon-reload'
  rm "$root/fixture/$fixture"
done
echo 'PASS a failed or ineffective stop aborts the uninstall before any file is removed'

# Reinstalling after an uninstall keeps the operator's TLS pair and config.
use_root uninstall
cp -a "$root/etc/kioskctl" "$work/kept-etc"
run /bin/bash /src/install.sh
expect_status 0 'reinstall after uninstall'
assert_installed "$bundle_a"
for file in config.yaml tls/server.crt tls/server.key; do
  cmp -s "$work/kept-etc/$file" "$root/etc/kioskctl/$file" || fail "reinstall replaced $file"
done
echo 'PASS install.sh after an uninstall redeploys and reuses the kept config and TLS pair'

# --- Rollback ---------------------------------------------------------------
# A deployment from bundle A is saved, upgraded to bundle B, then rolled back.
rollback_fixture() {  # NAME [install.sh ARGS]
  install_fixture "$@"
  mkdir -p "$root/var/backups"
  rollback --save /var/backups/kioskctl-a/  # a trailing slash names the same directory
  expect_status 0 '--save'
  source_dir=$bundle_b
  run /bin/bash /src/install.sh
  expect_status 0 'upgrade to bundle B'
  assert_installed "$bundle_b"
}

rollback_fixture rollback --activate
assert_release "$bundle_a" "$root/var/backups/kioskctl-a"
(cd "$root/var/backups/kioskctl-a" && sha256sum --quiet --strict -c SHA256SUMS) || fail 'snapshot SHA256SUMS invalid'
[[ $(wc -l < "$root/var/backups/kioskctl-a/SHA256SUMS") == "${#deployed[@]}" ]] || fail 'snapshot lists extra files'
echo 'PASS rollback-0.6.sh --save copies the installed deployment with a SHA256SUMS manifest'

for dir in etc/kioskctl var/lib/kioskctl var/lib/other opt/other-app; do
  rm -rf "$work/kept/$dir"; mkdir -p "$work/kept/$dir"; cp -a "$root/$dir/." "$work/kept/$dir/"
done
cp "$root/etc/passwd" "$root/etc/group" "$work/kept/"
source_dir=$bundle_b
rollback /var/backups/kioskctl-a
expect_status 0 'rollback'
assert_installed "$bundle_a"
echo 'PASS rollback restores the binary, web assets, session script and units of the saved release, root-owned'

for dir in etc/kioskctl var/lib/kioskctl var/lib/other opt/other-app; do
  diff -r --no-dereference "$work/kept/$dir" "$root/$dir" || fail "rollback changed /$dir"
done
cmp -s "$work/kept/passwd" "$root/etc/passwd" && cmp -s "$work/kept/group" "$root/etc/group" || fail 'rollback changed accounts'
echo 'PASS rollback leaves the config, TLS pair, config backups, data and accounts untouched'

assert_call_order 'systemctl stop kioskctl-agent.service kioskctl-browser.service' \
  'systemctl is-active kioskctl-agent.service' 'systemctl is-active kioskctl-browser.service' \
  'systemctl daemon-reload' 'systemctl start kioskctl-agent.service kioskctl-browser.service'
[[ $(unit_state kioskctl-agent.service) == active && $(unit_state kioskctl-browser.service) == active ]] \
  || fail 'units not running after rollback'
[[ $(unit_state other.service) == active ]] || fail 'rollback stopped an unrelated service'
echo 'PASS rollback stops the running units, reloads systemd, then starts the same units again'

replaced=("$root"/opt/kioskctl.replaced-*)
[[ ${#replaced[@]} == 1 && -f ${replaced[0]}/SHA256SUMS ]] || fail 'no copy of the replaced deployment'
assert_release "$bundle_b" "${replaced[0]}"
expect_output "${replaced[0]#"$root"}"
rollback "${replaced[0]#"$root"}"
expect_status 0 'roll forward with the replaced copy'
assert_installed "$bundle_b"
echo 'PASS rollback keeps the replaced deployment as a snapshot that rolls forward again'

uninstall
expect_status 0 'uninstall after rollbacks'
expect_output "Kept the rollback snapshot ${replaced[0]#"$root"}"
assert_release "$bundle_b" "${replaced[0]}"
echo 'PASS uninstall keeps rollback snapshots in /opt/kioskctl.replaced-* and names them'

rollback_fixture rollback-inactive
rollback /var/backups/kioskctl-a
expect_status 0 'rollback with the Browser inactive'
assert_installed "$bundle_a"
assert_call_order 'systemctl stop kioskctl-agent.service' 'systemctl is-active kioskctl-agent.service' 'systemctl daemon-reload' 'systemctl start kioskctl-agent.service'
if grep -E '^systemctl (stop|start|enable|disable|restart).*kioskctl-browser' "$work/calls"; then
  fail 'rollback changed the Browser activation'
fi
[[ $(unit_state kioskctl-browser.service) == inactive ]] || fail 'rollback started the Browser'
echo 'PASS rollback does not start a Browser that was not running'

# --- Invalid rollback input: a clear non-zero exit before any change --------
rollback_fixture rollback-invalid --activate
snap=/var/backups/kioskctl-a
# bad_input DESCRIPTION EXPECTED-STATUS MESSAGE ARGS... — the root must be unchanged.
bad_input() {
  local what=$1 code=$2 message=$3
  shift 3
  snapshot
  rollback "$@"
  expect_status "$code" "$what"
  expect_output "$message"
  expect_output 'Nothing was changed'
  assert_unchanged
}
# variant NAME — a copy of the valid snapshot to break; prints its path in the sandbox.
variant() {
  rm -rf "$root/var/backups/$1"
  cp -a "$root$snap" "$root/var/backups/$1"
  echo "/var/backups/$1"
}
resum() { (cd "$root$1" && sha256sum usr/local/bin/kioskctl opt/kioskctl/web/index.html opt/kioskctl/web/app.js \
  opt/kioskctl/web/style.css opt/kioskctl/scripts/kioskctl-session \
  etc/systemd/system/kioskctl-agent.service etc/systemd/system/kioskctl-browser.service > SHA256SUMS); }

bad_input 'no argument' 2 'Usage:'
bad_input 'unknown option' 2 "unknown option '--force'" --force "$snap"
bad_input 'two snapshots' 2 'Usage:' "$snap" "$snap"
bad_input 'missing directory' 1 'is not a directory' /var/backups/missing
echo 'PASS missing or malformed arguments exit non-zero before any change'

mkdir -p "$root/opt/kioskctl.backup-20250101-000000"
cp -a "$root/opt/kioskctl/." "$root/opt/kioskctl.backup-20250101-000000/"
bad_input 'old-style /opt backup' 1 'has no SHA256SUMS' /opt/kioskctl.backup-20250101-000000
v=$(variant tampered); printf 'tampered\n' >> "$root$v/opt/kioskctl/web/app.js"
bad_input 'tampered file' 1 'does not match its checksum' "$v"
v=$(variant unlisted); sed -i '/style.css/d' "$root$v/SHA256SUMS"
bad_input 'file not in the manifest' 1 'SHA256SUMS does not list opt/kioskctl/web/style.css' "$v"
v=$(variant incomplete); rm "$root$v/opt/kioskctl/web/style.css"
bad_input 'missing file' 1 'opt/kioskctl/web/style.css is missing' "$v"
# Extra entries carry a correct checksum, so only the manifest check rejects
# them. ../../../etc/passwd resolves to the fake root's passwd on both sides.
for extra in opt/kioskctl/web/extra.js ../../../etc/passwd; do
  v=$(variant extra)
  [[ $extra != opt/* ]] || printf 'extra\n' > "$root$v/$extra"
  (cd "$root$v" && sha256sum "$extra" >> SHA256SUMS)
  bad_input "unexpected manifest entry $extra" 1 "lists '$extra', which is not part of a KioskCTL deployment" "$v"
done
v=$(variant duplicate); sed -n '1p' "$root$v/SHA256SUMS" >> "$root$v/SHA256SUMS"
bad_input 'duplicate manifest entry' 1 'more than once' "$v"
v=$(variant linked-file); ln -sf /usr/local/bin/kioskctl "$root$v/usr/local/bin/kioskctl"
bad_input 'symlinked file' 1 "passes through the symlink $v/usr/local/bin/kioskctl" "$v"
v=$(variant linked-dir); rm -rf "$root$v/opt"; ln -s /opt "$root$v/opt"
bad_input 'symlinked directory' 1 "passes through the symlink $v/opt;" "$v"
echo 'PASS a snapshot that is not complete, intact and free of symlinks is rejected before any change'

v=$(variant bad-binary); printf '#!/bin/bash\nexit 1\n' > "$root$v/usr/local/bin/kioskctl"; resum "$v"
bad_input 'binary that does not run' 1 "'--version' failed" "$v"
v=$(variant noexec-binary); chmod 0644 "$root$v/usr/local/bin/kioskctl"
bad_input 'binary not executable' 1 'not executable' "$v"
mkdir -p "$root/fixture"; : > "$root/fixture/check-config-fails"
bad_input 'binary rejects the config' 1 'config.yaml.backup-' "$snap"
rm -r "$root/fixture"
echo 'PASS a snapshot binary that does not run or rejects the current config is rejected before any change'

resum /
bad_input 'snapshot is the live system' 1 'the installed deployment itself' /
rm "$root/SHA256SUMS"
cp "$root/etc/passwd" "$work/passwd"; sed -i '/^kiosk:/d' "$root/etc/passwd"
bad_input 'no kiosk account' 1 "no 'kiosk' account" "$snap"
cp "$work/passwd" "$root/etc/passwd"
uid=1000
snapshot
rollback "$snap"
expect_status 1 'rollback as non-root'
expect_output 'run as root'
assert_unchanged
uid=0
echo 'PASS rollback refuses the live system as input, a host without the kiosk account and non-root callers'

bad_input '--save into an existing directory' 1 'already exists' --save "$snap"
bad_input '--save without a directory' 2 'Usage:' --save
bad_input '--save with an option as directory' 2 "not the option '--help'" --save --help
bad_input '--save after the directory' 2 '--save must be the first argument' /var/backups/new --save
uid=1000
bad_input '--save as non-root' 1 'run as root' --save /var/backups/new
uid=0
mv "$root/opt/kioskctl/web/style.css" "$work/style.css"
bad_input '--save of an incomplete deployment' 1 '/opt/kioskctl/web/style.css' --save /var/backups/new
[[ ! -e $root/var/backups/new ]] || fail '--save created a partial snapshot'
mv "$work/style.css" "$root/opt/kioskctl/web/style.css"
echo 'PASS --save refuses an existing directory or an incomplete deployment before writing anything'

# --- Rollback onto an uninstalled Kiosk, with a restrictive umask ----------------
rollback_fixture rollback-after-uninstall --activate
uninstall
expect_status 0 'uninstall before rollback'
umask 027
rollback /var/backups/kioskctl-a
umask 022
expect_status 0 'rollback after an uninstall'
assert_installed "$bundle_a"
for dir in /opt/kioskctl /opt/kioskctl/web /opt/kioskctl/scripts; do
  [[ $(stat -c %a "$root$dir") == 755 ]] || fail "$dir recreated with mode $(stat -c %a "$root$dir")"
done
expect_output 'no copy of it was kept'
replaced=("$root"/opt/kioskctl.replaced-*)
[[ ! -e ${replaced[0]} ]] || fail 'a copy of an incomplete deployment was kept'
refute_call '^systemctl (start|stop)'
echo 'PASS rollback onto an uninstalled Kiosk recreates 0755 directories, keeps no copy and starts nothing'

# --- Rollback service failures -----------------------------------------------
use_root rollback-invalid
mkdir -p "$root/fixture"; : > "$root/fixture/systemctl-stop-fails"
snapshot
rollback "$snap"
expect_status 1 'rollback with a failing stop'
expect_output 'No file was changed'
diff -r --no-dereference "$work/before" "$root" || fail 'files changed after a failed stop'
cmp -s "$work/before.owners" "$owners" || fail 'ownership records changed after a failed stop'
rm "$root/fixture/systemctl-stop-fails"; : > "$root/fixture/systemctl-stop-leaves-active"
snapshot
rollback "$snap"
expect_status 1 'rollback with a unit still running'
expect_output 'No file was changed'
diff -r --no-dereference "$work/before" "$root" || fail 'files changed while a unit was running'
rm "$root/fixture/systemctl-stop-leaves-active"
echo 'PASS a failed or ineffective stop aborts the rollback before any file changes'

: > "$root/fixture/systemctl-start-fails"
rollback "$snap"
expect_status 1 'rollback with a failing start'
assert_installed "$bundle_a"
expect_output 'files are restored'
expect_output 'journalctl'
rm -r "$root/fixture"
echo 'PASS a failed start after the restore exits non-zero with the state and recovery steps'
