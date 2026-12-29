#!/bin/bash
# Requires Linux, bubblewrap with user namespaces, Bash and GNU coreutils.
# Run the unchanged installer in a disposable root with no host PATH or network.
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
for cmd in bash cp date mv sed sha256sum; do mounts+=(--ro-bind "$(type -P "$cmd")" "/bin/$cmd"); done
for cmd in id getent install rm; do mounts+=(--ro-bind "$(type -P "$cmd")" "/helpers/$cmd"); done
for cmd in id getent install rm groupadd useradd groupmod usermod systemctl loginctl openssl chown pacman; do
  mounts+=(--ro-bind "$PWD/tests/install-harness/stub.sh" "/bin/$cmd")
done
# Some installer probes deliberately swallow command failures. Keep an independent
# record so even an ignored unknown command makes the harness fail.
printf '%s\n' 'command_not_found_handle() { echo "UNSTUBBED $*" >> /calls; return 127; }' > "$work/bash-env"

# The release bundle the installer deploys from: the installer and its companion files.
bundle="$work/bundle"
mkdir "$bundle"
cp -a install.sh examples scripts systemd web "$bundle/"
stub="$PWD/tests/install-harness/stub.sh"
: > "$work/calls"

# Per-scenario knobs: the bundle mounted at /src, KIOSKCTL_BINARY, the installer
# path as invoked, and additional bwrap options (environment, binds, --chdir).
reset_knobs() {
  source_dir=$bundle binary=/fixture/kioskctl installer=/src/install.sh
  bwrap_env=() bwrap_binds=()
}
reset_knobs
sandbox() {
  bwrap --unshare-all --die-with-parent --clearenv --setenv PATH /bin \
    --setenv BASH_ENV /bash-env --setenv KIOSKCTL_BINARY "$binary" "${bwrap_env[@]}" \
    --bind "$root" / --bind "$work/calls" /calls --bind "$owners" /owners --dev /dev \
    --dir /usr/local/bin --ro-bind "$source_dir" /src \
    --ro-bind "$stub" /fixture/kioskctl \
    --ro-bind "$work/bash-env" /bash-env "${mounts[@]}" "${bwrap_binds[@]}" \
    "$@"
}
run_install() {
  : > "$work/calls"
  status=0
  sandbox /bin/bash "$installer" "$@" > "$work/output" 2>&1 || status=$?
  if grep -q '^UNSTUBBED ' "$work/calls"; then cat "$work/calls" >&2; exit 1; fi
}
fail() { echo "FAIL: $*" >&2; cat "$work/output" >&2; exit 1; }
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
# The installer prints the fingerprint of the certificate now in the fake root.
assert_fingerprint_printed() {
  grep -qxF "TLS certificate SHA-256 fingerprint (pin this in your browser or client): FP:$(< "$root/etc/kioskctl/tls/server.crt")" \
    "$work/output" || fail "$1: TLS certificate fingerprint not printed"
}

# Effective owner of a path in the fake root: the last install/chown that set it
# (directly, or through a recursive chown of a parent); the installer runs as root.
owner_of() {
  local spec recursive dest result=root:root
  while read -r spec recursive dest; do
    if [[ $dest == "$1" || ($recursive == -R && $1 == "$dest"/*) ]]; then result=$spec; fi
  done < "$owners"
  echo "$result"
}
assert_file() {  # owner:group octal-mode path
  [[ -e $root$3 ]] || fail "$3 missing"
  [[ $(stat -c %a "$root$3") == "$2" ]] || fail "$3 has mode $(stat -c %a "$root$3"), expected $2"
  [[ $(owner_of "$3") == "$1" ]] || fail "$3 owned by $(owner_of "$3"), expected $1"
}
assert_deployed() {  # owner:group octal-mode bundle-relative-source installed-path
  assert_file "$1" "$2" "$4"
  cmp -s "$bundle/$3" "$root$4" || fail "$4 differs from $3"
}

new_root() {
  root="$work/$1" owners="$work/$1.owners"
  etc="$root/etc"
  mkdir -p "$etc"
  : > "$owners"
  printf 'root:x:0:0::/root:/bin/bash\n' > "$etc/passwd"
  printf 'root:x:0:\n' > "$etc/group"
  reset_knobs
}
use_root() {  # rerun against a root left by an earlier scenario
  root="$work/$1" owners="$work/$1.owners" etc="$work/$1/etc"
  reset_knobs
}
snapshot() {
  sandbox /bin/bash -c :  # materialize mount points before the snapshot
  rm -rf "$work/before"
  cp -a "$root" "$work/before"
}
# Nothing changed: same tree, no ownership changes, only read-only probes.
assert_unchanged() {
  diff -r "$work/before" "$root" || fail "fake root changed"
  [[ ! -s $owners ]] || fail "ownership changed: $(< "$owners")"
  if grep -Ev '^(id|getent) |^kioskctl (--version|--config [^ ]+ (check-config|print-config))$' "$work/calls"; then
    fail 'mutating or service call before validation finished'
  fi
}
# try-restart is not an activation change: it restarts only a running Browser.
browser_activation_call='^systemctl (enable|disable|start|stop|restart|mask) (--now )?([^ ]+ )*kioskctl-browser|^kioskctl .*(enable|disable)$'
# Any service call on SeatD. Anchored on systemctl: pacman also names the seatd package.
seatd_call='^systemctl .*seatd'

# --- Runtime packages: a baseline only, never a Driver ---------------------
# Drivers are hardware-facing packages the Operator installs (spec #39).
drivers=(mesa pipewire pipewire-audio pipewire-alsa pipewire-pulse wireplumber
  alsa-card-profiles alsa-utils rtkit)
baseline=(cage chromium wlr-randr seatd brightnessctl ca-certificates curl unzip
  noto-fonts noto-fonts-emoji)
# The packages pacman was asked to install, one per line.
installed_packages() {
  local cmd rest arg
  local -a args
  while read -r cmd rest; do
    [[ $cmd == pacman ]] || continue
    read -ra args <<< "$rest"
    for arg in "${args[@]}"; do [[ $arg == -* ]] || echo "$arg"; done
  done < "$work/calls"
}
# assert_packages LIST-FILE WHAT: every baseline package and no Driver.
assert_packages() {
  local pkg
  for pkg in "${baseline[@]}"; do grep -qxF "$pkg" "$1" || fail "$2: $pkg missing"; done
  for pkg in "${drivers[@]}"; do
    if grep -qxF "$pkg" "$1"; then fail "$2: Driver $pkg listed"; fi
  done
  [[ $(sort -u "$1" | wc -l) == "${#baseline[@]}" ]] || fail "$2: unexpected packages: $(sort -u "$1" | tr '\n' ' ')"
}

new_root dry-run
snapshot
run_install --dry-run
[[ $status == 0 ]] || fail "--dry-run exited $status"
assert_unchanged
sed -n 's/^  \([^ ]*\)$/\1/p' "$work/output" > "$work/dry-run-packages"
assert_packages "$work/dry-run-packages" '--dry-run package list'
grep -qx "Total: ${#baseline[@]} packages" "$work/output" || fail '--dry-run total is wrong'
for group in 'Kiosk runtime:' 'Utilities:' 'Fonts:'; do grep -qxF "$group" "$work/output" || fail "--dry-run lacks $group"; done
if grep -qx 'Audio:' "$work/output"; then fail '--dry-run still prints an Audio group'; fi
echo 'PASS --dry-run lists the baseline packages and no Driver, and changes nothing'

# --- Fresh Install ---------------------------------------------------------
# The fake root has no Driver (no mesa, no audio stack) installed.
new_root fresh
run_install
[[ $status == 0 ]] || fail "fresh install exited $status"
installed_packages > "$work/fresh-packages"
assert_packages "$work/fresh-packages" 'Fresh Install pacman calls'
echo 'PASS a Fresh Install with no Driver present installs the baseline and no Driver'
assert_call_order 'groupadd --system kiosk' 'useradd --system --gid kiosk --home-dir /var/lib/kiosk --create-home --shell /usr/sbin/nologin kiosk'
grep -q '^kiosk:' "$etc/passwd"
echo 'PASS fresh install'

for asset in index.html app.js style.css; do
  assert_deployed root:root 644 "web/$asset" "/opt/kioskctl/web/$asset"
done
assert_deployed root:root 755 scripts/kioskctl-session /opt/kioskctl/scripts/kioskctl-session
assert_deployed root:root 644 systemd/kioskctl-agent.service /etc/systemd/system/kioskctl-agent.service
assert_deployed root:root 644 systemd/kioskctl-browser.service /etc/systemd/system/kioskctl-browser.service
assert_deployed root:kiosk 640 examples/config.yaml /etc/kioskctl/config.yaml
assert_file root:root 755 /usr/local/bin/kioskctl
cmp -s "$stub" "$root/usr/local/bin/kioskctl" || fail 'binary not deployed'
for dir in /opt/kioskctl /opt/kioskctl/web /opt/kioskctl/scripts /etc/kioskctl /var/lib/kioskctl; do
  assert_file root:root 755 "$dir"
done
echo 'PASS fresh install deploys binary, config, units, session script and web assets'

assert_file kiosk:kiosk 700 /var/lib/kioskctl/chromium
assert_file kiosk:kiosk 755 /var/lib/kioskctl/screensaver
[[ $(owner_of /etc/kioskctl/tls) == root:* ]] || fail 'TLS directory not root-owned'
[[ $(stat -c %a "$root/etc/kioskctl/tls") == 700 ]] || fail 'TLS directory not 0700'
if grep -E '^(kiosk|803):[^ ]* [^ ]+ /(etc|opt|usr)(/|$)' "$owners"; then fail 'config or application files handed to kiosk'; fi
refute_call '^chown -R (kiosk|803)'
echo 'PASS profile is kiosk:kiosk 0700; config, TLS and application files stay root-owned'

grep -q 'Warning: Xwayland' "$work/output" || fail 'no Xwayland warning'
echo 'PASS missing Xwayland warns and the install succeeds'

refute_call "$browser_activation_call"
refute_call "$seatd_call"
[[ ! -e $root/etc/kioskctl/kiosk.enabled ]] || fail 'kiosk mode enabled without --activate'
grep -qF 'kioskctl enable && sudo systemctl enable --now kioskctl-browser.service' "$work/output" \
  || fail 'enable command not printed'
assert_call_order 'systemctl daemon-reload' 'systemctl enable --now kioskctl-agent.service'
echo 'PASS fresh install leaves kiosk mode, SeatD and the Browser alone and prints the enable command'

# --- Fresh Install with --activate ----------------------------------------
new_root activate
bwrap_binds=(--ro-bind "$stub" /bin/Xwayland)
run_install --activate
[[ $status == 0 ]] || fail "--activate install exited $status"
assert_call_order 'systemctl daemon-reload' \
  'systemctl enable --now seatd.service' \
  'kioskctl --config /etc/kioskctl/config.yaml enable' \
  'systemctl enable --now kioskctl-browser.service' || fail '--activate order is not SeatD, kiosk mode, Browser'
[[ $(grep -cE "$seatd_call" "$work/calls") == 1 ]] || fail '--activate: expected exactly one SeatD call'
[[ -f $root/etc/kioskctl/kiosk.enabled ]] || fail 'kiosk mode not enabled'
if grep -q 'Xwayland' "$work/output"; then fail 'Xwayland warning although Xwayland exists'; fi
echo 'PASS --activate starts SeatD, then enables kiosk mode, then starts the Browser'

# --- Reruns keep the activation choice -------------------------------------
use_root fresh
run_install
[[ $status == 0 ]] || fail "rerun exited $status"
grep -q "Account 'kiosk' already exists" "$work/output"
refute_call "$browser_activation_call"
[[ ! -e $root/etc/kioskctl/kiosk.enabled ]] || fail 'rerun enabled kiosk mode'
use_root activate
run_install
[[ $status == 0 ]] || fail "rerun exited $status"
refute_call "$browser_activation_call"
[[ -f $root/etc/kioskctl/kiosk.enabled ]] || fail 'rerun disabled kiosk mode'
echo 'PASS reruns keep the existing enabled/disabled choice'

# --- Configured kiosk-owned state ------------------------------------------
printf 'browser:\n  url: https://example.com\n  user_data_dir: %s\nscreensaver:\n  image_dir: %s\n' \
  /var/lib/kiosk/browser-profile /var/lib/kiosk/slides > "$work/custom-config"
new_root custom-state
bwrap_binds=(--ro-bind "$work/custom-config" /fixture/print-config)
run_install
[[ $status == 0 ]] || fail "custom-state install exited $status"
assert_file kiosk:kiosk 700 /var/lib/kiosk/browser-profile
assert_file kiosk:kiosk 755 /var/lib/kiosk/slides
[[ ! -e $root/var/lib/kioskctl/chromium ]] || fail 'default profile created although another is configured'
echo 'PASS configured profile and screensaver directories are created for kiosk'

unsafe=0
for dir in /etc/kioskctl /var/log/kiosk /run/kioskctl/profile /var/lib/kioskctl \
  /var/lib/kioskctl/plugins/x /var/lib/kiosk/../../../etc /var/lib/kiosk/link/profile; do
  printf 'browser:\n  user_data_dir: %s\n' "$dir" > "$work/unsafe-config"
  new_root "unsafe-state-$((unsafe++))"
  mkdir -p "$root/var/lib/kiosk" && ln -s /etc "$root/var/lib/kiosk/link"
  bwrap_binds=(--ro-bind "$work/unsafe-config" /fixture/print-config)
  snapshot
  run_install
  [[ $status != 0 ]] || fail "unsafe user_data_dir $dir accepted"
  grep -q "browser.user_data_dir '$dir" "$work/output" || fail "unsafe user_data_dir $dir not named"
  assert_unchanged
done
echo 'PASS a profile path outside kiosk state, or through a symlink, aborts before any mutation'

new_root unreadable-config
bwrap_binds=(--ro-bind "$stub" /fixture/print-config-fails)
snapshot
run_install
[[ $status != 0 ]] || fail 'print-config failure ignored'
grep -q 'could not read' "$work/output" || fail 'print-config failure not reported'
assert_unchanged
echo 'PASS a config that print-config cannot read aborts before any mutation'

new_root relative-invocation
installer=install.sh bwrap_binds=(--chdir /src)
run_install
[[ $status == 0 ]] || fail "'bash install.sh' from the bundle exited $status"
assert_deployed root:root 644 web/index.html /opt/kioskctl/web/index.html
echo "PASS 'bash install.sh' from the bundle directory finds the companion files"

# --- Validation before mutation --------------------------------------------
new_root missing-companion
source_dir="$work/bundle-missing"
cp -a "$bundle" "$source_dir"
rm "$source_dir/web/app.js"
snapshot
run_install
[[ $status != 0 ]] || fail 'missing companion file accepted'
grep -q 'web/app.js' "$work/output" || fail 'missing file not named'
assert_unchanged
echo 'PASS a missing companion file aborts before any mutation'

printf '#!/bin/bash\nexit 1\n' > "$work/broken-kioskctl"
chmod 0755 "$work/broken-kioskctl"
for bad in /fixture/broken-kioskctl /fixture/absent-kioskctl; do
  new_root "invalid-binary-${bad##*/}"
  bwrap_binds=(--ro-bind "$work/broken-kioskctl" /fixture/broken-kioskctl)
  binary=$bad
  snapshot
  run_install
  [[ $status != 0 ]] || fail "invalid binary $bad accepted"
  grep -q "binary $bad" "$work/output" || fail 'invalid binary not named'
  assert_unchanged
done
echo 'PASS an invalid or missing binary aborts before any mutation'

new_root custom-target
bwrap_env=(--setenv KIOSKCTL_TARGET /srv/kioskctl)
snapshot
run_install
[[ $status != 0 ]] || fail 'non-default KIOSKCTL_TARGET accepted'
grep -q 'KIOSKCTL_TARGET=/srv/kioskctl is not supported' "$work/output" || fail 'no clear target message'
assert_unchanged
[[ ! -s $work/calls ]] || fail 'commands ran before the target check'
echo 'PASS non-default KIOSKCTL_TARGET exits non-zero with no mutation'

# --- Existing scenarios -----------------------------------------------------
new_root conflict
printf 'kiosk:x:803:804::/var/lib/kiosk:/bin/bash\n' >> "$etc/passwd"
printf 'kioskctl:x:716:825::/var/lib/kioskctl:/bin/bash\n' >> "$etc/passwd"
printf 'kioskctl:x:825:\n' >> "$etc/group"
snapshot
run_install
[[ $status == 2 ]]
grep -Eq 'both.*kiosk.*kioskctl' "$work/output"
diff -r "$work/before" "$root"
if grep -Ev '^(id|getent) ' "$work/calls"; then echo 'Unexpected conflict call' >&2; exit 1; fi
echo 'PASS both accounts: no mutations or service calls'

# --- Legacy Account migration ----------------------------------------------
# A machine set up by the 0.6.0 installer: kioskctl (716:825) with home
# /var/lib/kioskctl, which is also the data directory, a saved config, a
# supplementary group the installer does not manage, and both units running.
legacy_root() {
  new_root "$1"
  printf 'kioskctl:x:716:825::/var/lib/kioskctl:/usr/sbin/nologin\n' >> "$etc/passwd"
  printf 'kioskctl:x:825:\nvideo:x:985:kioskctl\nkioskdata:x:990:operator,kioskctl\n' >> "$etc/group"
  local data=$root/var/lib/kioskctl
  mkdir -p "$data/chromium/Default" "$data/screensaver" "$data/plugins/digital-signage/assets" "$etc/kioskctl"
  printf '{"homepage":"https://saved.example"}\n' > "$data/chromium/Default/Preferences"
  printf 'slide\n' > "$data/screensaver/slide1.jpg"
  printf 'asset\n' > "$data/plugins/digital-signage/assets/a.png"
  printf 'browser:\n  url: https://saved.example\n' > "$etc/kioskctl/config.yaml"
  printf '716:825 -R /var/lib/kioskctl\nroot:825 - /etc/kioskctl/config.yaml\n' >> "$owners"
  printf 'kioskctl-agent.service active\nkioskctl-browser.service active\n' > "$root/systemd-state"
  rm -rf "$work/legacy-data"
  cp -a "$data" "$work/legacy-data"
  cp -a "$etc/kioskctl/config.yaml" "$work/legacy-config"
  # Per-user settings that live in $HOME, e.g. the saved audio device.
  mkdir -p "$data/.local/state/wireplumber" "$data/.pki/nssdb"
  printf 'default.audio.sink=hdmi\n' > "$data/.local/state/wireplumber/default-nodes"
  printf 'cert\n' > "$data/.pki/nssdb/cert9.db"
}
# Every owner recorded in the ledger resolves to an account or group by name or number.
assert_no_orphan_owner() {
  local spec recursive dest
  while read -r spec recursive dest; do
    grep -qE "^${spec%%:*}:|^[^:]*:[^:]*:${spec%%:*}:" "$etc/passwd" || fail "$dest owned by unknown user ${spec%%:*}"
    grep -qE "^${spec#*:}:|^[^:]*:[^:]*:${spec#*:}:" "$etc/group" || fail "$dest owned by unknown group ${spec#*:}"
  done < "$owners"
}
refute_call_between() {  # first-call last-call regex
  local line inside=false
  while IFS= read -r line; do
    [[ $line != "$1" ]] || inside=true
    [[ $line != "$2" ]] || return 0
    if $inside && [[ $line =~ $3 ]]; then fail "'$line' ran between '$1' and '$2'"; fi
  done < "$work/calls"
  fail "'$2' never ran"
}
service_start_call='^(systemctl (start|restart|enable)|kioskctl .*enable$)'

legacy_root migration
run_install
[[ $status == 0 ]] || fail "migration exited $status"
assert_call_order 'systemctl stop kioskctl-agent.service kioskctl-browser.service' \
  'systemctl is-active kioskctl-agent.service' 'systemctl is-active kioskctl-browser.service' \
  'usermod -l kiosk -d /var/lib/kiosk -s /usr/sbin/nologin kioskctl' 'groupmod -n kiosk kioskctl' \
  'install -m 0644 /src/systemd/kioskctl-agent.service /src/systemd/kioskctl-browser.service /etc/systemd/system/' \
  'systemctl daemon-reload' 'systemctl enable --now kioskctl-agent.service' 'systemctl start kioskctl-browser.service'
refute_call_between 'systemctl stop kioskctl-agent.service kioskctl-browser.service' 'systemctl daemon-reload' "$service_start_call"
echo 'PASS migration order: stop, verified stop, rename, deploy, daemon-reload, start'

grep -qx 'kiosk:x:716:825::/var/lib/kiosk:/usr/sbin/nologin' "$etc/passwd" || fail 'UID, GID or home not as expected'
grep -qx 'kiosk:x:825:' "$etc/group" || fail 'group not renamed with its GID'
grep -qx 'video:x:985:kiosk' "$etc/group" || fail 'video membership lost'
grep -qx 'kioskdata:x:990:operator,kiosk' "$etc/group" || fail 'unmanaged supplementary group membership lost'
if grep -n kioskctl "$etc/passwd" "$etc/group"; then fail 'Legacy Account name left in the account database'; fi
diff -r "$work/legacy-data" "$root/var/lib/kioskctl" || fail 'data in /var/lib/kioskctl changed'
[[ $(< "$root/var/lib/kiosk/.local/state/wireplumber/default-nodes") == default.audio.sink=hdmi ]] \
  || fail 'home settings not at the new home'
[[ -f $root/var/lib/kiosk/.pki/nssdb/cert9.db ]] || fail 'home certificate store not at the new home'
# (mv keeps each entry's inode and owner; the path-based ledger cannot follow a move.)
refute_call '^chown .*/var/lib/kiosk'
cmp -s "$work/legacy-config" "$etc/kioskctl/config.yaml" || fail 'saved config changed'
assert_file 716:825 700 /var/lib/kiosk
echo 'PASS migration keeps UID/GID, supplementary groups, saved settings and data'

assert_no_orphan_owner
[[ $(owner_of /var/lib/kioskctl/chromium/Default/Preferences) == 716:825 ]] || fail 'profile data changed owner'
assert_file kiosk:kiosk 700 /var/lib/kioskctl/chromium
refute_call '^chown -R [^ ]+ /(var/lib|run)'
echo 'PASS migration leaves no path owned by an orphan ID and no recursive chown of state'

legacy_root migration-browser-off
printf 'kioskctl-browser.service inactive\n' >> "$root/systemd-state"
run_install
[[ $status == 0 ]] || fail "migration with the Browser off exited $status"
assert_call_order 'systemctl stop kioskctl-agent.service' 'usermod -l kiosk -d /var/lib/kiosk -s /usr/sbin/nologin kioskctl'
refute_call "$browser_activation_call"
echo 'PASS migration does not start a Browser that was not running'

legacy_root migration-stop-fails
bwrap_binds=(--ro-bind "$stub" /fixture/systemctl-stop-fails)
run_install
[[ $status != 0 ]] || fail 'failed stop ignored'
grep -q "nothing was renamed" "$work/output" || fail 'failed stop: no state reported'
grep -q '^Recover: ' "$work/output" || fail 'failed stop: no recovery information'
grep -qF 'sudo systemctl start kioskctl-agent.service kioskctl-browser.service' "$work/output" || fail 'failed stop: no restart command'
refute_call '^(usermod|groupmod|chown|install) '
grep -q '^kioskctl:x:716:825:' "$etc/passwd" || fail 'account changed after a failed stop'
echo 'PASS a failing systemctl stop aborts before the rename with recovery information'

legacy_root migration-stop-unverified
bwrap_binds=(--ro-bind "$stub" /fixture/systemctl-stop-leaves-active)
run_install
[[ $status != 0 ]] || fail 'unit still active after stop ignored'
grep -q "kioskctl-agent.service is 'active' after the stop" "$work/output" || fail 'running unit not named'
grep -q '^Recover: ' "$work/output" || fail 'unverified stop: no recovery information'
refute_call '^(usermod|groupmod|chown|install) '
echo 'PASS a unit still running after the stop aborts before the rename'

legacy_root migration-start-fails
bwrap_binds=(--ro-bind "$stub" /fixture/systemctl-start-fails)
run_install
[[ $status != 0 ]] || fail 'failed start ignored'
grep -q 'starting the Agent failed' "$work/output" || fail 'failed start not reported'
grep -q "already migrated to 'kiosk'" "$work/output" || fail 'failed start: no state reported'
grep -q '^Recover: ' "$work/output" || fail 'failed start: no recovery information'
grep -q '^kiosk:x:716:825:' "$etc/passwd" || fail 'migration not completed before the start'
if grep -q 'To run the previous setup' "$work/output"; then fail 'old setup offered after the rename'; fi
grep -qF 'running before the migration: kioskctl-agent.service kioskctl-browser.service' "$work/output" \
  || fail 'failed start: units to bring back not named'
echo 'PASS a failing start exits non-zero with recovery information'

legacy_root migration-midway-fails
bwrap_binds=(--ro-bind "$stub" /fixture/openssl-fails)
run_install
[[ $status == 1 ]] || fail "failure after the rename exited $status"
grep -q 'failed at line [0-9]* during the migration' "$work/output" || fail 'mid-migration failure not reported'
grep -q "units are stopped and the account is renamed to 'kiosk'" "$work/output" || fail 'mid-migration: no state reported'
grep -q '^Recover: ' "$work/output" || fail 'mid-migration: no recovery information'
if grep -q 'To run the previous setup' "$work/output"; then fail 'old setup offered after the rename'; fi
refute_call "$service_start_call"
echo 'PASS a failure between the rename and the start reports the state and recovery'

legacy_root new-home-exists
mkdir "$root/var/lib/kiosk"
: > "$owners"
snapshot
run_install
[[ $status == 2 ]] || fail "existing /var/lib/kiosk: exited $status"
grep -q '/var/lib/kiosk already exists' "$work/output" || fail 'existing new home not reported'
assert_unchanged
echo 'PASS an existing /var/lib/kiosk stops the migration before any change'

legacy_root kiosk-group-conflict
printf 'kiosk:x:900:\n' >> "$etc/group"
: > "$owners"
snapshot
run_install
[[ $status == 2 ]] || fail "existing kiosk group: exited $status"
grep -q "'kiosk' group already exists" "$work/output" || fail 'group conflict not reported'
assert_unchanged
echo 'PASS an existing kiosk group stops the migration before any change'

if grep -nE 'systemctl (stop|start)[^#]*\|\| *(true|:)' install.sh; then fail 'stop/start errors suppressed'; fi
echo 'PASS no error suppression around stop/start'

# --- Reruns and Upgrades -----------------------------------------------------
# installed_root NAME [ARGS]: a Kiosk right after a successful Fresh Install.
installed_root() {
  new_root "$1"
  shift
  run_install "$@"
  [[ $status == 0 ]] || fail "fresh install of $root exited $status"
}
# changed_bundle NAME FILE: use a copy of the bundle with one file changed.
changed_bundle() {
  source_dir="$work/bundle-$1"
  rm -rf "$source_dir"
  cp -a "$bundle" "$source_dir"
  printf '\n# changed for %s\n' "$1" >> "$source_dir/$2"
}
snapshot_rerun() {
  snapshot
  cp "$owners" "$work/owners-before"
}
fingerprint_call='openssl x509 -noout -fingerprint -sha256 -in /etc/kioskctl/tls/server.crt'
readonly_calls="^(id|getent) |^kioskctl (--version|--config [^ ]+ (check-config|print-config))\$|^$fingerprint_call\$"
# Same tree (files, TLS, backups, passwd/group, unit state), same ownership
# ledger, and only calls matching the allowed regex.
assert_as_snapshot() {
  diff -r "$work/before" "$root" || fail "$2: fake root changed"
  cmp -s "$work/owners-before" "$owners" || fail "$2: ownership changed: $(diff "$work/owners-before" "$owners")"
  local rc=0 extra
  extra=$(grep -Ev "$1" "$work/calls") || rc=$?
  ((rc < 2)) || fail "$2: grep failed"
  [[ -z $extra ]] || fail "$2: mutating or service call: $extra"
}
count_backups() {
  local -a found
  shopt -s nullglob
  found=("$root"/etc/kioskctl/config.yaml.backup-*)
  shopt -u nullglob
  echo "${#found[@]}"
}
# has_backup_of FILE: some installer backup is byte-identical to FILE.
has_backup_of() {
  local backup
  for backup in "$root"/etc/kioskctl/config.yaml.backup-*; do
    if cmp -s "$1" "$backup"; then return 0; fi
  done
  return 1
}
tls=/etc/kioskctl/tls

# --- SeatD failure during --activate (#59) ---------------------------------
# The systemctl stub fails any start or enable --now that names seatd.service.
seatd_fails=(--ro-bind "$stub" /fixture/seatd-fails)
# assert_seatd_failure WHAT: nonzero exit, an error naming seatd.service, one SeatD
# attempt, and no kiosk-mode enable and no Browser activation after it. The
# migration's own Browser stop comes before SeatD, so only later calls count.
assert_seatd_failure() {
  local after
  [[ $status != 0 ]] || fail "$1: SeatD failure exited 0"
  grep -qx 'Error: starting SeatD failed: systemctl enable --now seatd.service' "$work/output" \
    || fail "$1: no error naming seatd.service"
  grep -q "^Recover: check 'systemctl status seatd.service'" "$work/output" || fail "$1: no recovery information"
  [[ $(grep -cE "$seatd_call" "$work/calls") == 1 ]] || fail "$1: expected exactly one SeatD call"
  grep -qx 'systemctl enable --now seatd.service' "$work/calls" || fail "$1: SeatD was not started with enable --now"
  after=$(sed '0,/^systemctl enable --now seatd\.service$/d' "$work/calls")
  if grep -E "$browser_activation_call" <<< "$after"; then fail "$1: kiosk mode or Browser activated after the SeatD failure"; fi
}

new_root seatd-fails
bwrap_binds=("${seatd_fails[@]}")
run_install --activate
assert_seatd_failure 'Fresh Install'
refute_call "$browser_activation_call"
[[ ! -e $root/etc/kioskctl/kiosk.enabled ]] || fail 'Fresh Install: kiosk mode marker written after a SeatD failure'
grep -q '^State: the account, application files and units are deployed' "$work/output" || fail 'Fresh Install: no state reported'
echo 'PASS a SeatD failure on a Fresh Install exits non-zero, names seatd.service, and enables neither kiosk mode nor the Browser'

installed_root seatd-fails-rerun --activate
bwrap_binds=("${seatd_fails[@]}")
run_install --activate
assert_seatd_failure 'unchanged rerun'
refute_call "$browser_activation_call"
[[ -f $root/etc/kioskctl/kiosk.enabled ]] || fail 'unchanged rerun: SeatD failure turned kiosk mode off'
echo 'PASS a SeatD failure on a rerun keeps kiosk mode as it was and leaves the Browser alone'

legacy_root seatd-fails-migration
bwrap_binds=("${seatd_fails[@]}")
run_install --activate
assert_seatd_failure 'Legacy Account migration'
grep -q "^State: the 'kioskctl' account was already migrated" "$work/output" || fail 'migration: no migration state reported'
grep -q '^Units that were running before the migration: .*kioskctl-browser.service' "$work/output" \
  || fail 'migration: units to bring back not named'
echo 'PASS a SeatD failure after a migration reports the migration state and the units to bring back'

installed_root rerun-fresh
[[ -s $root$tls/server.crt && -s $root$tls/server.key ]] || fail 'Fresh Install did not generate a TLS pair'
assert_call_order "openssl req -x509 -newkey rsa:4096 -keyout $tls/server.key -out $tls/server.crt -days 365 -nodes -subj /CN=kioskctl" \
  "chown -R root:kiosk $tls" "$fingerprint_call"
assert_fingerprint_printed 'Fresh Install'
[[ $(count_backups) == 0 ]] || fail 'Fresh Install made a config backup'
snapshot_rerun
run_install
[[ $status == 0 ]] || fail "unchanged rerun exited $status"
assert_as_snapshot "$readonly_calls|^pacman " 'unchanged rerun after a Fresh Install'
grep -q '^Unchanged rerun' "$work/output" || fail 'unchanged rerun not reported'
assert_fingerprint_printed 'unchanged rerun'
echo 'PASS an unchanged rerun after a Fresh Install changes nothing and restarts nothing'
echo 'PASS a Fresh Install and an unchanged rerun print the TLS certificate fingerprint'

installed_root rerun-active --activate
snapshot_rerun
run_install
[[ $status == 0 ]] || fail "unchanged rerun of an active Kiosk exited $status"
assert_as_snapshot "$readonly_calls|^pacman " 'unchanged rerun of an active Kiosk'
echo 'PASS an unchanged rerun of an active Kiosk restarts neither the Agent nor the Browser'

legacy_root rerun-migration
run_install
[[ $status == 0 ]] || fail "migration exited $status"
[[ $(count_backups) == 1 ]] || fail "migration made $(count_backups) config backups, expected 1"
snapshot_rerun
run_install
[[ $status == 0 ]] || fail "unchanged rerun after migration exited $status"
assert_as_snapshot "$readonly_calls|^pacman " 'unchanged rerun after migration'
echo 'PASS an unchanged rerun after a migration keeps files, TLS, backups and accounts and restarts nothing'

# One changed file of each kind makes an Upgrade.
printf '%s\n' "$(< "$stub")" '# kioskctl v2' > "$work/kioskctl-v2"
chmod 0755 "$work/kioskctl-v2"
for change in binary web/app.js scripts/kioskctl-session systemd/kioskctl-browser.service; do
  installed_root "upgrade-${change//\//-}" --activate
  rm -rf "$work/tls-before" && cp -a "$root$tls" "$work/tls-before"
  cp "$owners" "$work/owners-before"
  case $change in
    binary)
      binary=/fixture/v2/kioskctl bwrap_binds=(--ro-bind "$work/kioskctl-v2" /fixture/v2/kioskctl)
      expected=$work/kioskctl-v2 installed=/usr/local/bin/kioskctl ;;
    web/*|scripts/*)
      changed_bundle "${change//\//-}" "$change"
      expected=$source_dir/$change installed=/opt/kioskctl/$change ;;
    systemd/*)
      changed_bundle "${change//\//-}" "$change"
      expected=$source_dir/$change installed=/etc/systemd/system/${change#systemd/} ;;
  esac
  run_install
  [[ $status == 0 ]] || fail "Upgrade with a changed $change exited $status"
  cmp -s "$expected" "$root$installed" || fail "changed $change not redeployed to $installed"
  assert_call_order 'systemctl daemon-reload' 'systemctl enable kioskctl-agent.service' \
    'systemctl restart kioskctl-agent.service' 'systemctl try-restart kioskctl-browser.service'
  if grep -q '^Unchanged rerun' "$work/output"; then fail "changed $change reported as an unchanged rerun"; fi
  refute_call "$browser_activation_call"
  [[ -f $root/etc/kioskctl/kiosk.enabled ]] || fail 'Upgrade changed the activation choice'
  diff -r "$work/tls-before" "$root$tls" || fail 'Upgrade changed the TLS pair'
  refute_call '^openssl req '
  assert_fingerprint_printed "Upgrade with a changed $change"
  # (process substitution: under pipefail, diff's exit 1 would hide a grep match)
  if grep -F " $tls" <(diff "$work/owners-before" "$owners"); then fail 'Upgrade changed TLS ownership'; fi
done
echo 'PASS a changed binary, web asset, session script or unit is an Upgrade: redeploy, daemon-reload, restart'

installed_root upgrade-browser-off
changed_bundle upgrade-browser-off web/app.js
run_install
[[ $status == 0 ]] || fail "Upgrade with the Browser off exited $status"
refute_call "$browser_activation_call"
assert_call_order 'systemctl try-restart kioskctl-browser.service'
if grep -qx 'kioskctl-browser.service active' "$root/systemd-state"; then fail 'Upgrade started an inactive Browser'; fi
[[ ! -e $root/etc/kioskctl/kiosk.enabled ]] || fail 'Upgrade enabled kiosk mode'
echo 'PASS an Upgrade does not start a Browser that was not running'

installed_root backups
changed_bundle backups-1 web/app.js
run_install
[[ $status == 0 ]] || fail "first Upgrade exited $status"
[[ $(count_backups) == 1 ]] || fail "first Upgrade made $(count_backups) backups, expected 1"
has_backup_of "$root/etc/kioskctl/config.yaml" || fail 'backup differs from the config'
changed_bundle backups-2 web/style.css
run_install
[[ $status == 0 ]] || fail "second Upgrade exited $status"
[[ $(count_backups) == 1 ]] || fail 'Upgrade backed up a config that did not change'
printf 'browser:\n  url: https://edited.example\n' > "$root/etc/kioskctl/config.yaml"
changed_bundle backups-3 web/index.html
run_install
[[ $status == 0 ]] || fail "Upgrade after a config edit exited $status"
[[ $(count_backups) == 2 ]] || fail "changed config: $(count_backups) backups, expected 2"
has_backup_of "$root/etc/kioskctl/config.yaml" || fail 'edited config not backed up'
changed_bundle backups-4 web/app.js
run_install
[[ $status == 0 ]] || fail "Upgrade after the backed-up edit exited $status"
[[ $(count_backups) == 2 ]] || fail 'config compared with an older backup instead of the newest'
echo 'PASS a config backup is made only when the config differs from the newest backup'

new_root tls-operator
mkdir -p "$root$tls"
printf 'OPERATOR CERT\n' > "$root$tls/server.crt"
printf 'OPERATOR KEY\n' > "$root$tls/server.key"
rm -rf "$work/tls-before" && cp -a "$root$tls" "$work/tls-before"
run_install
[[ $status == 0 ]] || fail "install with an operator TLS pair exited $status"
diff -r "$work/tls-before" "$root$tls" || fail 'operator TLS pair changed'
refute_call '^openssl req '
grep -qxF 'TLS certificate SHA-256 fingerprint (pin this in your browser or client): FP:OPERATOR CERT' "$work/output" \
  || fail 'fingerprint of the operator certificate not printed'
refute_call "^chown .*$tls"
echo 'PASS an existing complete TLS pair is preserved byte for byte and its fingerprint printed'

new_root tls-unreadable
mkdir -p "$root$tls"
printf 'GARBAGE\n' > "$root$tls/server.crt"
printf 'GARBAGE\n' > "$root$tls/server.key"
run_install
[[ $status == 0 ]] || fail "install with an unreadable TLS certificate exited $status"
grep -qF "Warning: $tls/server.crt is not a readable PEM certificate. The Agent serves the Management API over HTTPS only" "$work/output" \
  || fail 'unreadable certificate: no warning'
if grep -q 'fingerprint (pin this' "$work/output"; then fail 'unreadable certificate: a fingerprint was printed'; fi
echo 'PASS an unreadable TLS certificate gets a warning that the Agent will not start, not a fingerprint'

for lone in server.crt server.key; do
  other=server.crt
  [[ $lone == server.key ]] || other=server.key
  new_root "tls-lone-${lone#server.}"
  mkdir -p "$root$tls"
  printf 'LONE\n' > "$root$tls/$lone"
  snapshot
  run_install
  [[ $status == 2 ]] || fail "lone $lone on a new Kiosk exited $status"
  grep -qF "$tls/$lone exists but $tls/$other does not" "$work/output" || fail "lone $lone: no clear error"
  grep -q 'Nothing was changed' "$work/output" || fail "lone $lone: no 'Nothing was changed'"
  assert_unchanged

  installed_root "tls-lone-${lone#server.}-installed"
  rm "$root$tls/$other"
  snapshot_rerun
  run_install
  [[ $status == 2 ]] || fail "lone $lone on an installed Kiosk exited $status"
  grep -qF "$tls/$lone exists but $tls/$other does not" "$work/output" || fail "lone $lone (installed): no clear error"
  assert_as_snapshot "$readonly_calls" "lone $lone on an installed Kiosk"
done
echo 'PASS a lone TLS certificate or key aborts with a clear error and nothing changed'

for missing in tls profile; do
  installed_root "rerun-missing-$missing"
  cp -a "$root$tls/server.crt" "$work/old-cert"
  if [[ $missing == tls ]]; then
    rm "$root$tls/server.crt" "$root$tls/server.key"
  else
    rmdir "$root/var/lib/kioskctl/chromium"
  fi
  run_install
  [[ $status == 0 ]] || fail "rerun with missing $missing exited $status"
  if grep -q '^Unchanged rerun' "$work/output"; then fail "missing $missing reported as an unchanged rerun"; fi
  [[ -s $root$tls/server.crt && -s $root$tls/server.key ]] || fail "TLS pair missing after the rerun"
  if [[ $missing == tls ]] && cmp -s "$work/old-cert" "$root$tls/server.crt"; then fail 'TLS pair not regenerated'; fi
  assert_file kiosk:kiosk 700 /var/lib/kioskctl/chromium
  assert_call_order 'systemctl daemon-reload' 'systemctl restart kioskctl-agent.service'
done
echo 'PASS a rerun with the TLS pair or profile directory missing recreates it and restarts the Agent'

# The newest backup is chosen by timestamp and counter, ignoring other names.
installed_root backup-order
cfg=$root/etc/kioskctl/config.yaml
printf 'older\n' > "$cfg.backup-20261201-000000-2"
cp -a "$cfg" "$cfg.backup-20261201-000000-10"
printf 'hand-made\n' > "$cfg.backup-zz-manual"
changed_bundle backup-order web/app.js
run_install
[[ $status == 0 ]] || fail "Upgrade with seeded backups exited $status"
[[ $(count_backups) == 3 ]] || fail 'newest backup misjudged: -10 is newer than -2, and hand-named files do not count'
echo 'PASS the newest backup is chosen by timestamp and counter, not by name order'

installed_root rerun-activate
snapshot_rerun
run_install --activate
[[ $status == 0 ]] || fail "unchanged rerun with --activate exited $status"
grep -q '^Unchanged rerun' "$work/output" || fail 'unchanged rerun with --activate not reported'
assert_call_order 'kioskctl --config /etc/kioskctl/config.yaml enable' 'systemctl enable --now kioskctl-browser.service'
refute_call '^(install|cp|chown) |^openssl req |^systemctl (daemon-reload|restart|try-restart) |kioskctl-agent'
echo 'PASS an unchanged rerun with --activate only turns on kiosk mode and the Browser'

# --- Obsolete tty1 autologin drop-in (#52) -----------------------------------
# KioskCTL 0.3–0.5 installed this drop-in. The fixture is the shipped template
# byte for byte, final newline included (systemd/getty@tty1.service.d/
# kioskctl-autologin.conf, git blob 5f171e4, deleted in ac81ad5).
dropin_dir=/etc/systemd/system/getty@tty1.service.d
dropin=$dropin_dir/kioskctl-autologin.conf
historical_dropin=$work/historical-autologin.conf
printf '[Service]\nExecStart=\nExecStart=-/sbin/agetty --autologin kioskctl --noclear %%I $TERM\nType=idle\n' \
  > "$historical_dropin"
[[ $(sha256sum < "$historical_dropin") == 'a3828e6d5ffba0820e6492a5c7eb6673b3a5214c7cf0f10780263b5385c58c74  -' ]] \
  || fail 'fixture is not the historical drop-in'
dropin_re=${dropin//./\\.}
# seed_dropin: the historical drop-in, an operator override next to it, and the
# temporary files the 0.3–0.5 Python installer could leave behind (one of them
# with the exact historical content). Copies go to $work/dropin-before.
seed_dropin() {
  mkdir -p "$root$dropin_dir"
  cp "$historical_dropin" "$root$dropin"
  printf '[Service]\nTTYVTDisallocate=no\n' > "$root$dropin_dir/operator.conf"
  cp "$historical_dropin" "$root$dropin_dir/.kioskctl-autologin-k3x9q1"
  printf '[Service]\nExec' > "$root$dropin_dir/.kioskctl-autologin-partial"
  rm -rf "$work/dropin-before" && cp -a "$root$dropin_dir" "$work/dropin-before"
}
# The removed drop-in is gone and everything else in the directory is untouched.
assert_only_dropin_removed() {
  [[ ! -e $root$dropin && ! -L $root$dropin ]] || fail "$1: historical drop-in not removed"
  rm "$work/dropin-before/kioskctl-autologin.conf"
  diff -r "$work/dropin-before" "$root$dropin_dir" || fail "$1: other files in $dropin_dir changed"
  grep -qF "Removed the obsolete tty1 autologin drop-in $dropin" "$work/output" || fail "$1: removal not reported"
  grep -qF "Kept $dropin_dir/operator.conf:" "$work/output" || fail "$1: operator.conf not reported"
  if grep -F '.kioskctl-autologin-' "$work/output"; then fail "$1: leftover temporary files reported"; fi
  [[ $(grep -c '^rm ' "$work/calls") == 1 ]] || fail "$1: expected one rm call: $(grep '^rm ' "$work/calls")"
  grep -qxF "rm -f -- $dropin" "$work/calls" || fail "$1: rm call is not for the drop-in alone"
}

# Migration: removed after the rename, before daemon-reload.
legacy_root autologin-migration
seed_dropin
run_install
[[ $status == 0 ]] || fail "migration with the historical drop-in exited $status"
assert_only_dropin_removed 'migration'
assert_call_order 'groupmod -n kiosk kioskctl' "rm -f -- $dropin" 'systemctl daemon-reload' \
  'systemctl enable --now kioskctl-agent.service'
echo 'PASS migration removes the historical tty1 drop-in before daemon-reload and keeps other files'

# Repeat run: nothing else is removed and nothing is reloaded for the cleanup.
snapshot_rerun
run_install
[[ $status == 0 ]] || fail "rerun after the drop-in cleanup exited $status"
assert_as_snapshot "$readonly_calls|^pacman " 'rerun after the drop-in cleanup'
grep -qF "Kept $dropin_dir/operator.conf:" "$work/output" || fail 'rerun: operator.conf not reported'
if grep -q 'Removed the obsolete' "$work/output"; then fail 'rerun reported another removal'; fi
echo 'PASS a repeat run after the cleanup removes nothing and does not reload systemd'

# Already renamed: a Kiosk migrated by an installer without this cleanup. The
# rerun is otherwise unchanged; it removes the drop-in and reloads systemd once.
legacy_root autologin-renamed
run_install
[[ $status == 0 ]] || fail "migration without a drop-in exited $status"
grep -q '^kiosk:x:716:825:' "$etc/passwd" || fail 'account not renamed'
seed_dropin
snapshot_rerun
run_install
[[ $status == 0 ]] || fail "rerun with an already-renamed account exited $status"
assert_only_dropin_removed 'already renamed'
assert_call_order "rm -f -- $dropin" 'systemctl daemon-reload'
rm "$work/before$dropin"
assert_as_snapshot "$readonly_calls|^pacman |^rm -f -- $dropin_re\$|^systemctl daemon-reload\$" 'already renamed'
[[ $(grep -c '^systemctl daemon-reload$' "$work/calls") == 1 ]] || fail 'already renamed: expected one daemon-reload'
echo 'PASS an already-renamed Kiosk Account still gets the exact drop-in removed, with one daemon-reload and no restart'

snapshot_rerun
run_install
[[ $status == 0 ]] || fail "repeat run with an already-renamed account exited $status"
assert_as_snapshot "$readonly_calls|^pacman " 'repeat run, already renamed'
echo 'PASS a repeat run on the already-renamed Kiosk removes nothing and does not reload systemd'

# Upgrade of a Kiosk that already has the Kiosk Account: removed before the
# reload, then the usual Upgrade restarts.
installed_root autologin-upgrade
seed_dropin
changed_bundle autologin-upgrade web/app.js
run_install
[[ $status == 0 ]] || fail "Upgrade with the historical drop-in exited $status"
assert_only_dropin_removed 'Upgrade'
assert_call_order "rm -f -- $dropin" 'systemctl daemon-reload' 'systemctl restart kioskctl-agent.service'
echo 'PASS an Upgrade removes the historical drop-in before daemon-reload'

# Fresh Install (no account at all) with the drop-in left behind.
new_root autologin-fresh
seed_dropin
run_install
[[ $status == 0 ]] || fail "Fresh Install with the historical drop-in exited $status"
assert_only_dropin_removed 'Fresh Install'
assert_call_order "rm -f -- $dropin" 'systemctl daemon-reload' 'systemctl enable --now kioskctl-agent.service'
echo 'PASS a Fresh Install removes the historical drop-in before daemon-reload'

# A drop-in that cannot be removed is reported and does not stop a migration.
legacy_root autologin-readonly
mkdir -p "$root$dropin_dir"
cp "$historical_dropin" "$root$dropin"
bwrap_binds=(--ro-bind "$root$dropin_dir" "$dropin_dir")
run_install
[[ $status == 0 ]] || fail "migration with a read-only drop-in exited $status"
cmp -s "$historical_dropin" "$root$dropin" || fail 'read-only drop-in changed'
grep -qF "Warning: could not remove the obsolete tty1 autologin drop-in $dropin" "$work/output" \
  || fail 'failed removal not reported'
if grep -q 'Removed the obsolete\|during the migration' "$work/output"; then fail 'failed removal reported as done or as a migration failure'; fi
grep -q '^kiosk:x:716:825:' "$etc/passwd" || fail 'migration not completed'
assert_call_order "rm -f -- $dropin" 'systemctl daemon-reload' 'systemctl enable --now kioskctl-agent.service'
echo 'PASS a drop-in that cannot be removed is reported and the migration finishes'

# Absent: no drop-in in an existing drop-in directory.
installed_root autologin-absent
mkdir -p "$root$dropin_dir"
snapshot_rerun
run_install
[[ $status == 0 ]] || fail "rerun with no drop-in exited $status"
assert_as_snapshot "$readonly_calls|^pacman " 'no drop-in'
if grep -qi 'autologin\|getty' "$work/output"; then fail 'absent drop-in reported'; fi
echo 'PASS an absent drop-in is a no-op'

# Modified: anything but the exact historical bytes, or not a regular file, is
# kept and reported, both on an unchanged rerun and during a migration.
printf '%s' "$(< "$historical_dropin")" > "$work/dropin-no-newline"
{ cat "$historical_dropin"; echo; } > "$work/dropin-extra-newline"
sed 's/--autologin kioskctl/--autologin kiosk/' "$historical_dropin" > "$work/dropin-edited"
for variant in no-newline extra-newline edited linked-file; do
  installed_root "autologin-modified-$variant"
  mkdir -p "$root$dropin_dir"
  if [[ $variant == linked-file ]]; then
    cp "$historical_dropin" "$root/etc/kioskctl/autologin-copy.conf"
    ln -s ../../../kioskctl/autologin-copy.conf "$root$dropin"  # relative, so the snapshot diff resolves it too
  else
    cp "$work/dropin-$variant" "$root$dropin"
  fi
  snapshot_rerun
  run_install
  [[ $status == 0 ]] || fail "rerun with a $variant drop-in exited $status"
  assert_as_snapshot "$readonly_calls|^pacman " "$variant drop-in"
  grep -qF "Warning: kept $dropin:" "$work/output" || fail "$variant drop-in not reported"
  if grep -q 'Removed the obsolete' "$work/output"; then fail "$variant drop-in reported as removed"; fi
done
legacy_root autologin-modified-migration
mkdir -p "$root$dropin_dir"
cp "$work/dropin-edited" "$root$dropin"
run_install
[[ $status == 0 ]] || fail "migration with an edited drop-in exited $status"
cmp -s "$work/dropin-edited" "$root$dropin" || fail 'migration changed an edited drop-in'
grep -qF "Warning: kept $dropin:" "$work/output" || fail 'migration: edited drop-in not reported'
refute_call '^rm '
echo 'PASS a modified, newline-changed or symlinked drop-in is kept and reported'
