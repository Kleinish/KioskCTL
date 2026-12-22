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
for cmd in bash cp date sed; do mounts+=(--ro-bind "$(type -P "$cmd")" "/bin/$cmd"); done
for cmd in id getent install; do mounts+=(--ro-bind "$(type -P "$cmd")" "/helpers/$cmd"); done
for cmd in id getent install groupadd useradd groupmod usermod systemctl loginctl openssl chown pacman; do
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
browser_activation_call='^systemctl .*(enable|disable|start|stop|restart|mask).*kioskctl-browser|^kioskctl .*(enable|disable)$'

# --- Fresh Install ---------------------------------------------------------
new_root fresh
run_install
[[ $status == 0 ]] || fail "fresh install exited $status"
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
[[ ! -e $root/etc/kioskctl/kiosk.enabled ]] || fail 'kiosk mode enabled without --activate'
grep -qF 'kioskctl enable && sudo systemctl enable --now kioskctl-browser.service' "$work/output" \
  || fail 'enable command not printed'
assert_call_order 'systemctl daemon-reload' 'systemctl enable --now kioskctl-agent.service'
echo 'PASS fresh install leaves the Browser inactive and prints the enable command'

# --- Fresh Install with --activate ----------------------------------------
new_root activate
bwrap_binds=(--ro-bind "$stub" /bin/Xwayland)
run_install --activate
[[ $status == 0 ]] || fail "--activate install exited $status"
assert_call_order 'systemctl daemon-reload' \
  'kioskctl --config /etc/kioskctl/config.yaml enable' \
  'systemctl enable --now kioskctl-browser.service'
[[ -f $root/etc/kioskctl/kiosk.enabled ]] || fail 'kiosk mode not enabled'
if grep -q 'Xwayland' "$work/output"; then fail 'Xwayland warning although Xwayland exists'; fi
echo 'PASS --activate enables kiosk mode before starting the Browser'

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

new_root migration
printf 'kioskctl:x:716:825::/var/lib/kioskctl:/bin/bash\n' >> "$etc/passwd"
printf 'kioskctl:x:825:\n' >> "$etc/group"
run_install
[[ $status == 0 ]]
assert_call_order 'systemctl stop kioskctl-agent.service kioskctl-browser.service' \
  'usermod -l kiosk -d /var/lib/kiosk -m kioskctl' 'groupmod -n kiosk kioskctl' \
  'chown -R 716:825 /var/lib/kiosk'
grep -q '^kiosk:x:716:825:' "$etc/passwd"
grep -q '^kiosk:x:825:' "$etc/group"
echo 'PASS migration: legacy UID and GID retained'
