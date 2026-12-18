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
for cmd in bash date sed; do mounts+=(--ro-bind "$(type -P "$cmd")" "/bin/$cmd"); done
for cmd in id getent install; do mounts+=(--ro-bind "$(type -P "$cmd")" "/helpers/$cmd"); done
for cmd in id getent install groupadd useradd groupmod usermod systemctl loginctl openssl chown pacman; do
  mounts+=(--ro-bind "$PWD/tests/install-harness/stub.sh" "/bin/$cmd")
done
# Some installer probes deliberately swallow command failures. Keep an independent
# record so even an ignored unknown command makes the harness fail.
printf '%s\n' 'command_not_found_handle() { echo "UNSTUBBED $*" >> /calls; return 127; }' > "$work/bash-env"
sandbox() {
  bwrap --unshare-all --die-with-parent --clearenv --setenv PATH /bin \
    --setenv BASH_ENV /bash-env --setenv KIOSKCTL_BINARY /fixture/kioskctl \
    --bind "$root" / --bind "$work/calls" /calls --dev /dev \
    --dir /usr/local/bin --ro-bind "$PWD/install.sh" /install.sh \
    --ro-bind "$PWD/tests/install-harness/stub.sh" /fixture/kioskctl \
    --ro-bind "$work/bash-env" /bash-env "${mounts[@]}" \
    "$@"
}
run_install() {
  : > "$work/calls"
  status=0
  sandbox /bin/bash /install.sh > "$work/output" 2>&1 || status=$?
  if grep -q '^UNSTUBBED ' "$work/calls"; then cat "$work/calls" >&2; exit 1; fi
}
assert_call_order() {
  local expected line
  for expected do
    while IFS= read -r line; do [[ $line != "$expected" ]] || continue 2; done
    echo "Missing or out of order: $expected" >&2; return 1
  done
} < "$work/calls"

new_root() {
  root="$work/$1"
  etc="$root/etc"
  mkdir -p "$etc"
  printf 'root:x:0:0::/root:/bin/bash\n' > "$etc/passwd"
  printf 'root:x:0:\n' > "$etc/group"
}
new_root fresh
run_install
[[ $status == 0 ]]
assert_call_order 'groupadd --system kiosk' 'useradd --system --gid kiosk --home-dir /var/lib/kiosk --create-home --shell /usr/sbin/nologin kiosk'
grep -q '^kiosk:' "$etc/passwd"
echo 'PASS fresh install'

new_root conflict
printf 'kiosk:x:803:804::/var/lib/kiosk:/bin/bash\n' >> "$etc/passwd"
printf 'kioskctl:x:716:825::/var/lib/kioskctl:/bin/bash\n' >> "$etc/passwd"
printf 'kioskctl:x:825:\n' >> "$etc/group"
sandbox /bin/bash -c :  # materialize mount points before the snapshot
cp -a "$root" "$work/before"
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
