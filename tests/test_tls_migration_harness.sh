#!/bin/bash
# Requires Linux, bubblewrap with user namespaces, Bash, GNU coreutils,
# openssl and cargo (or KIOSKCTL_TEST_BINARY pointing at a built kioskctl).
#
# Upgrades a plain-HTTP KioskCTL 0.6.20 install to this release (#13) and
# rolls it back, in disposable fake roots. The legacy root is made by the
# 0.6.20 installer (tests/tls-migration-fixtures/install-0.6.20.sh) with a
# stand-in for the schema-12 binary and the legacy config fixture. The Upgrade
# runs this release's install.sh with the REAL kioskctl binary and the REAL
# openssl, so the certificate, the config migration and check-config are the
# real ones. Then the upgraded Agent itself is started in the fake root and
# called over HTTPS on the configured port with the legacy Admin Token.
# systemctl, accounts and pacman are the recording stub in tests/install-harness.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'echo "Harness failed at line $LINENO" >&2; cat "$work"/{output,calls} >&2 || :' ERR

bin=${KIOSKCTL_TEST_BINARY:-target/debug/kioskctl}
if [[ ! -x $bin ]]; then cargo build --quiet; fi
command -v openssl >/dev/null || { echo "This harness needs openssl, as the installer does." >&2; exit 1; }
fixtures=$PWD/tests/tls-migration-fixtures
legacy_token=legacy-http-token-5e1b9a
legacy_port=8443

# Only the dynamic loader, libraries and explicitly selected tools are visible.
mounts=()
for dir in /lib /lib64 /usr/lib /usr/lib64; do
  [[ ! -d $dir ]] || mounts+=(--ro-bind "$dir" "$dir")
done
for cmd in bash cat cp date mkdir mktemp mv rm rmdir sed sha256sum sleep; do
  mounts+=(--ro-bind "$(type -P "$cmd")" "/bin/$cmd")
done
for cmd in id getent install; do mounts+=(--ro-bind "$(type -P "$cmd")" "/helpers/$cmd"); done
stub="$PWD/tests/install-harness/stub.sh"
for cmd in id getent install groupadd useradd groupmod usermod loginctl chown pacman Xwayland; do
  mounts+=(--ro-bind "$stub" "/bin/$cmd")
done
# The real openssl, recorded like the stubs. It reads /openssl.cnf instead of
# a host file: the [req] and [v3_ca] settings of upstream OpenSSL's default
# openssl.cnf (which Arch ships as /etc/ssl/openssl.cnf, and Debian too),
# which make the installer's `openssl req -x509` write a v3
# certificate on a real Kiosk. With no config at all, older OpenSSL releases
# (such as the CI runner's) write a v1 certificate, which the Agent (rustls)
# refuses.
mounts+=(--ro-bind "$(type -P openssl)" /helpers/openssl)
printf '#!/bin/bash\nprintf "%%s\\n" "openssl $*" >> /calls\nexec /helpers/openssl "$@"\n' > "$work/openssl"
# systemctl: the stub, plus the config schema at the moment the Agent is
# (re)started, so the harness can see that the migration came first.
printf '%s\n' '#!/bin/bash' \
  'case " $* " in *" kioskctl-agent.service "*) printf "agent %s with %s\n" "$1" "$(sed -n "s/^version: //p" /etc/kioskctl/config.yaml)" >> /calls ;; esac' \
  'exec /helpers/systemctl "$@"' > "$work/systemctl"
printf '%s\n' '[req]' 'distinguished_name = req_distinguished_name' 'x509_extensions = v3_ca' \
  '[req_distinguished_name]' '[v3_ca]' 'subjectKeyIdentifier = hash' \
  'authorityKeyIdentifier = keyid:always,issuer' 'basicConstraints = critical,CA:true' > "$work/openssl.cnf"
chmod 0755 "$work/openssl" "$work/systemctl"
mounts+=(--ro-bind "$work/openssl" /bin/openssl --ro-bind "$work/openssl.cnf" /openssl.cnf
  --ro-bind "$stub" /helpers/systemctl --ro-bind "$work/systemctl" /bin/systemctl)
printf '%s\n' 'command_not_found_handle() { echo "UNSTUBBED $*" >> /calls; return 127; }' > "$work/bash-env"

# --- Release bundles ---------------------------------------------------------
# legacy: the 0.6.20 release directory. Its installer and binary are the
# fixtures; its shipped config is the legacy config fixture. Every deployed
# file differs from the new release, so the snapshot and rollback are visible.
legacy="$work/bundle-0.6.20"
mkdir "$legacy"
cp -a systemd scripts web "$legacy/"
mkdir "$legacy/examples"
cp "$fixtures/config-0.6.20-http.yaml" "$legacy/examples/config.yaml"
install -m 0755 "$fixtures/install-0.6.20.sh" "$legacy/install.sh"
install -m 0755 "$fixtures/kioskctl-0.6.20-http" "$legacy/kioskctl"
for f in web/index.html web/app.js web/style.css scripts/kioskctl-session \
  systemd/kioskctl-agent.service systemd/kioskctl-browser.service; do
  printf '\n# 0.6.20\n' >> "$legacy/$f"
done
# new: this checkout as a release directory, with the real binary.
new="$work/bundle-new"
mkdir "$new"
cp -a install.sh uninstall.sh systemd scripts web examples "$new/"
install -m 0755 "$bin" "$new/kioskctl"
: > "$work/calls"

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

sandbox() {
  bwrap --unshare-all --die-with-parent --uid 0 --gid 0 --clearenv --setenv PATH /bin \
    --setenv BASH_ENV /bash-env --setenv KIOSKCTL_BINARY /src/kioskctl \
    --setenv OPENSSL_CONF /openssl.cnf \
    --bind "$root" / --bind "$work/calls" /calls --bind "$owners" /owners --dev /dev --proc /proc \
    --dir /usr/local/bin --tmpfs /tmp --ro-bind "$source_dir" /src \
    --ro-bind "$work/bash-env" /bash-env "${mounts[@]}" "$@"
}
run() {  # COMMAND... — output in $work/output, exit code in $status
  : > "$work/calls"
  status=0
  sandbox "$@" > "$work/output" 2>&1 || status=$?
  if grep -q '^UNSTUBBED ' "$work/calls"; then cat "$work/calls" "$work/output" >&2; exit 1; fi
}
fail() { echo "FAIL: $*" >&2; cat "$work/output" >&2; exit 1; }
expect_status() { [[ $status == "$1" ]] || fail "$2: exited $status, expected $1"; }
expect_output() { grep -qF -- "$1" "$work/output" || fail "output lacks: $1"; }
# expect_output_order LINE... — each fixed string occurs, in this order.
expect_output_order() {
  local expected line
  for expected do
    while IFS= read -r line; do [[ $line != *"$expected"* ]] || continue 2; done
    fail "output lacks, or has out of order: $expected"
  done
} < "$work/output"
unit_state() {
  local unit state result=inactive
  while read -r unit state; do [[ $unit != "$1" ]] || result=$state; done < "$root/systemd-state"
  echo "$result"
}
assert_release() {  # BUNDLE — every deployed file is the one from BUNDLE
  local path
  for path in "${deployed[@]}"; do
    cmp -s "$1/$(bundle_path "$path")" "$root$path" || fail "$path is not the file from ${1##*/}"
  done
}
config_value() {  # KEY — a top-level or "  key:" value from the live config
  sed -n "s/^ *$1: *//p" "$root/etc/kioskctl/config.yaml" | head -n 1
}
fingerprint_of() { openssl x509 -noout -fingerprint -sha256 -in "$1" | sed 's/^[^=]*=//'; }
expiry_warning='Warning: the existing TLS certificate /etc/kioskctl/tls/server.crt expired on'
expiry_steps='Replacing an expired TLS certificate'

# legacy_root NAME — a plain-HTTP 0.6.20 Kiosk with the Agent and Browser
# running, and a rollback snapshot saved as docs/INSTALLATION.md says: with the
# new release's script, before its installer runs.
legacy_root() {
  root="$work/$1" owners="$work/$1.owners" source_dir=$legacy
  mkdir -p "$root/etc" "$root/var/backups"
  : > "$owners"
  printf 'root:x:0:0::/root:/bin/bash\n' > "$root/etc/passwd"
  printf 'root:x:0:\n' > "$root/etc/group"
  run /bin/bash /src/install.sh --activate
  expect_status 0 'the 0.6.20 install'
  assert_release "$legacy"
  cmp -s "$fixtures/config-0.6.20-http.yaml" "$root/etc/kioskctl/config.yaml" \
    || fail 'the 0.6.20 install did not install the legacy config'
  [[ $(unit_state kioskctl-agent.service) == active && $(unit_state kioskctl-browser.service) == active ]] \
    || fail 'the legacy Kiosk is not running'
  source_dir=$new
  run /src/scripts/rollback-0.6.sh --save /var/backups/kioskctl-0.6.20
  expect_status 0 'rollback-0.6.sh --save'
}
upgrade() {
  source_dir=$new
  run /bin/bash /src/install.sh
}
# assert_https_agent — start the upgraded Agent in the fake root, as its unit
# does, and call it over HTTPS on the configured port (the sandbox has its own
# network, so the port is the config's own 8443). Prints the served
# certificate's fingerprint to $work/served.
assert_https_agent() {
  local probe="$work/probe.sh"
  cat > "$probe" <<'EOF'
#!/bin/bash
# probe.sh PORT TOKEN — run the Agent, then call it over HTTPS on PORT.
port=$1 token=$2
/usr/local/bin/kioskctl serve 2> /tmp/agent.log &
agent=$!
for _ in $(seq 1 300); do
  [[ $(< /tmp/agent.log) != *'listening on'* && -d /proc/$agent ]] || break
  sleep 0.1
done
cat /tmp/agent.log
request() {  # [TOKEN] — the status line of GET /api/plugins over HTTPS
  local header=
  [[ -z ${1:-} ]] || header="X-API-Key: $1"$'\r\n'
  printf 'GET /api/plugins HTTP/1.1\r\nHost: kiosk\r\nConnection: close\r\n%s\r\n' "$header" \
    | openssl s_client -connect "127.0.0.1:$port" -quiet 2>/dev/null | sed -n '1s/\r$//p'
}
echo "with the legacy token: $(request "$token")"
echo "without a token: $(request)"
echo "with the default token: $(request CHANGE_ME)"
openssl s_client -connect "127.0.0.1:$port" </dev/null 2>/dev/null \
  | openssl x509 -noout -fingerprint -sha256 | sed 's/^[^=]*=/served: /'
kill "$agent"
EOF
  chmod 0755 "$probe"
  run --ro-bind "$probe" /probe.sh --ro-bind "$(type -P seq)" /bin/seq /probe.sh "$legacy_port" "$legacy_token"
  expect_output "listening on https://0.0.0.0:$legacy_port (plain HTTP from loopback only)"
  expect_output "with the legacy token: HTTP/1.1 200 OK"
  expect_output "without a token: HTTP/1.1 401 Unauthorized"
  expect_output "with the default token: HTTP/1.1 401 Unauthorized"
  sed -n 's/^served: //p' "$work/output" > "$work/served"
  [[ -s $work/served ]] || fail 'no certificate was served'
}
# assert_migrated_upgrade — the Upgrade backed up the legacy config, migrated
# it, validated the result, then restarted the Agent with it.
assert_migrated_upgrade() {
  local backups
  expect_status 0 'the Upgrade'
  assert_release "$new"
  backups=("$root"/etc/kioskctl/config.yaml.backup-*)
  [[ ${#backups[@]} == 1 ]] || fail "expected one config backup, found ${#backups[@]}"
  cmp -s "$fixtures/config-0.6.20-http.yaml" "${backups[0]}" || fail 'the backup is not the legacy config'
  expect_output_order "Backed up the config to ${backups[0]#"$root"}" \
    "Migrated /etc/kioskctl/config.yaml from schema 12 to schema 13" \
    "first restore its config: sudo cp -a ${backups[0]#"$root"} /etc/kioskctl/config.yaml" \
    "Verifying config..." "configuration is valid (schema 13)"
  grep -qx 'agent restart with 13' "$work/calls" || fail 'the Agent was not restarted on the migrated config'
  if grep -E '^agent .* with 12$' "$work/calls"; then fail 'the Agent was (re)started on the schema-12 config'; fi
  [[ $(config_value version) == 13 && $(config_value token) == "$legacy_token" \
     && $(config_value port) == "$legacy_port" && $(config_value host) == 0.0.0.0 ]] \
    || fail "migrated config: version $(config_value version), token $(config_value token), port $(config_value port)"
  [[ $(stat -c %a "$root/etc/kioskctl/config.yaml") == 640 ]] || fail 'the migration changed the config mode'
  [[ ! -e $root/etc/kioskctl/config.yaml.tmp ]] || fail 'the migration left config.yaml.tmp'
  expect_output "TLS certificate SHA-256 fingerprint (pin this in your browser or client): $(fingerprint_of "$root/etc/kioskctl/tls/server.crt")"
}

# --- Upgrade a legacy install that already has a pair ------------------------
# The 0.6.20 installer already generated /etc/kioskctl/tls (the Agent did not
# use it). The Upgrade keeps that pair and the Agent serves it.
legacy_root keeps-pair
cp -a "$root/etc/kioskctl/tls" "$work/legacy-tls"
upgrade
assert_migrated_upgrade
expect_output 'Keeping the existing TLS pair in /etc/kioskctl/tls.'
diff -r "$work/legacy-tls" "$root/etc/kioskctl/tls" || fail 'the Upgrade changed the existing pair'
if grep -E '^openssl req' "$work/calls"; then fail 'the Upgrade generated a pair although one existed'; fi
echo 'PASS an Upgrade of a plain-HTTP install backs up the config, migrates it to schema 13, validates it, then restarts the Agent'
echo 'PASS an existing pair is kept byte for byte, and the installer prints its fingerprint'
openssl x509 -noout -checkend 0 -in "$root/etc/kioskctl/tls/server.crt" > /dev/null || fail 'fixture: the 0.6.20 pair is not valid'
if grep -i expir "$work/output"; then fail 'the Upgrade warned about the expiry of a valid certificate'; fi
echo 'PASS a valid existing certificate gives no expiry warning; the pair is kept byte for byte'

assert_https_agent
[[ $(< "$work/served") == "$(fingerprint_of "$root/etc/kioskctl/tls/server.crt")" ]] || fail 'the Agent serves another certificate'
echo 'PASS the upgraded Agent serves HTTPS on the configured port with the existing pair and the same Admin Token'

# --- Rollback: the existing flow, then forward again ------------------------
cp -a "$root" "$work/before-rollback"
run /src/scripts/rollback-0.6.sh /var/backups/kioskctl-0.6.20
expect_status 1 'rollback onto the migrated config'
expect_output 'the saved kioskctl rejects /etc/kioskctl/config.yaml. Restore the /etc/kioskctl/config.yaml.backup-<timestamp> that matches that release first, then rerun. Nothing was changed.'
diff -r --no-dereference "$work/before-rollback" "$root" || fail 'the refused rollback changed the Kiosk'
if grep -E '^systemctl' "$work/calls"; then fail 'the refused rollback touched a service'; fi
echo 'PASS rollback with the migrated config still in place stops before any change and names the config backup'

backup=("$root"/etc/kioskctl/config.yaml.backup-*)
run /bin/cp -a "${backup[0]#"$root"}" /etc/kioskctl/config.yaml  # the command the Upgrade printed
expect_status 0 'restoring the config backup'
run /src/scripts/rollback-0.6.sh /var/backups/kioskctl-0.6.20
expect_status 0 'rollback after restoring the config backup'
assert_release "$legacy"
cmp -s "$fixtures/config-0.6.20-http.yaml" "$root/etc/kioskctl/config.yaml" || fail 'the config is not the legacy config'
diff -r "$work/legacy-tls" "$root/etc/kioskctl/tls" || fail 'the rollback changed the pair'
[[ $(unit_state kioskctl-agent.service) == active && $(unit_state kioskctl-browser.service) == active ]] \
  || fail 'the Agent and Browser are not running after the rollback'
grep -qx 'agent start with 12' "$work/calls" || fail 'the rollback did not start the Agent on the legacy config'
run /usr/local/bin/kioskctl --config /etc/kioskctl/config.yaml check-config
expect_status 0 'the 0.6.20 binary on the restored config'
echo 'PASS restoring the config backup, then rollback-0.6.sh, returns the 0.6.20 files and config and starts the Agent and Browser again'

upgrade
expect_status 0 'upgrading again after the rollback'
assert_release "$new"
[[ $(config_value version) == 13 && $(config_value token) == "$legacy_token" ]] || fail 'the second Upgrade did not migrate'
echo 'PASS after a rollback, rerunning the new installer upgrades and migrates again'

# --- Upgrade a legacy install without a pair --------------------------------
legacy_root generates-pair
rm -r "$root/etc/kioskctl/tls"
upgrade
assert_migrated_upgrade
expect_output 'Generating a self-signed TLS pair in /etc/kioskctl/tls…'
grep -qE '^openssl req -x509 -newkey rsa:4096 -keyout /etc/kioskctl/tls/server.key -out /etc/kioskctl/tls/server.crt ' "$work/calls" \
  || fail 'the Upgrade did not run the installer openssl command'
[[ $(stat -c %a "$root/etc/kioskctl/tls") == 700 ]] || fail 'TLS directory mode'
grep -qx 'root:kiosk -R /etc/kioskctl/tls' "$owners" || fail 'the generated pair is not root:kiosk'
echo 'PASS an Upgrade of a plain-HTTP install without a pair generates one (root:kiosk, 0700) and prints its fingerprint'
assert_https_agent
[[ $(< "$work/served") == "$(fingerprint_of "$root/etc/kioskctl/tls/server.crt")" ]] || fail 'the Agent serves another certificate'
echo 'PASS the upgraded Agent serves the generated certificate over HTTPS on the configured port with the same Admin Token'

# --- Upgrade a legacy install whose pair has expired -------------------------
# 0.6 installers made the pair valid for 365 days, and nothing checked it while
# the Agent was plain HTTP. The Upgrade warns, points to the replacement steps
# and carries on; it never replaces the pair itself, so a pinned fingerprint
# does not change behind the Operator's back. The pair is made with `openssl
# ca`, whose -startdate/-enddate every supported OpenSSL release accepts.
expired="$work/expired-pair"
mkdir -p "$expired/ca"
: > "$expired/ca/index.txt"
echo 01 > "$expired/ca/serial"
printf '%s\n' '[ca]' 'default_ca = expired' '[expired]' "database = $expired/ca/index.txt" \
  "new_certs_dir = $expired/ca" "serial = $expired/ca/serial" 'default_md = sha256' 'policy = any' \
  'unique_subject = no' 'x509_extensions = v3_ca' '[any]' 'commonName = supplied' \
  '[req]' 'distinguished_name = dn' '[dn]' '[v3_ca]' 'subjectKeyIdentifier = hash' \
  'authorityKeyIdentifier = keyid:always,issuer' 'basicConstraints = critical,CA:true' > "$expired/ca.cnf"
openssl req -new -newkey rsa:2048 -nodes -keyout "$expired/server.key" -subj /CN=kioskctl \
  -out "$expired/server.csr" -config "$expired/ca.cnf" 2> /dev/null
openssl ca -batch -config "$expired/ca.cnf" -selfsign -keyfile "$expired/server.key" -in "$expired/server.csr" \
  -out "$expired/server.crt" -startdate 20250101000000Z -enddate 20260101000000Z -notext 2> /dev/null
if openssl x509 -noout -checkend 0 -in "$expired/server.crt" > /dev/null; then fail 'fixture: the pair has not expired'; fi
legacy_root expired-pair
# Replace the contents only, so the 0.6.20 installer's owner and mode stay.
cat "$expired/server.crt" > "$root/etc/kioskctl/tls/server.crt"
cat "$expired/server.key" > "$root/etc/kioskctl/tls/server.key"
cp -a "$root/etc/kioskctl/tls" "$work/expired-tls"
upgrade
assert_migrated_upgrade
expect_output_order 'Keeping the existing TLS pair in /etc/kioskctl/tls.' \
  "$expiry_warning Jan  1 00:00:00 2026 GMT" \
  'Migrated /etc/kioskctl/config.yaml from schema 12 to schema 13' 'configuration is valid (schema 13)'
expect_output 'and /etc/kioskctl/tls/server.key are kept unchanged'
expect_output "see \"$expiry_steps\" in docs/INSTALLATION.md"
grep -qF "### $expiry_steps" docs/INSTALLATION.md || fail "docs/INSTALLATION.md has no section \"$expiry_steps\""
diff -r "$work/expired-tls" "$root/etc/kioskctl/tls" || fail 'the Upgrade changed the expired pair'
if grep -E '^openssl req' "$work/calls"; then fail 'the Upgrade generated a pair although one existed'; fi
echo 'PASS an expired existing certificate: the Upgrade warns, names the expiry date and the replacement steps, and carries on; the pair is kept byte for byte'
assert_https_agent
[[ $(< "$work/served") == "$(fingerprint_of "$expired/server.crt")" ]] || fail 'the Agent serves another certificate'
echo 'PASS the upgraded Agent still serves the expired certificate on the configured port with the same Admin Token'

# The documented replacement steps: move both files aside, rerun the installer.
run /bin/mv /etc/kioskctl/tls/server.crt /etc/kioskctl/tls/server.crt.expired
run /bin/mv /etc/kioskctl/tls/server.key /etc/kioskctl/tls/server.key.expired
upgrade
expect_status 0 'rerunning the installer after moving the expired pair aside'
expect_output 'Generating a self-signed TLS pair in /etc/kioskctl/tls…'
if grep -F "$expiry_warning" "$work/output"; then fail 'the new pair was reported as expired'; fi
openssl x509 -noout -checkend 0 -in "$root/etc/kioskctl/tls/server.crt" > /dev/null || fail 'the new certificate is not valid'
cmp -s "$expired/server.crt" "$root/etc/kioskctl/tls/server.crt.expired" && cmp -s "$expired/server.key" "$root/etc/kioskctl/tls/server.key.expired" \
  || fail 'the moved-aside pair changed'
grep -qx 'agent restart with 13' "$work/calls" || fail 'the Agent was not restarted with the new pair'
expect_output "TLS certificate SHA-256 fingerprint (pin this in your browser or client): $(fingerprint_of "$root/etc/kioskctl/tls/server.crt")"
echo 'PASS the documented replacement (move both files aside, rerun the installer) generates a valid pair, restarts the Agent and prints the new fingerprint'

# --- A legacy config the new release rejects --------------------------------
# 0.6.20 ignored admin.tls; this release validates it. The Upgrade stops
# before any change, so the plain-HTTP Kiosk keeps running as it was.
legacy_root rejected
sed -i "s/^    token: $legacy_token\$/&\n  tls: yes/" "$root/etc/kioskctl/config.yaml"
grep -qx '  tls: yes' "$root/etc/kioskctl/config.yaml" || fail 'fixture edit'
sandbox /bin/bash -c :  # create the bwrap mount points before the copy, so diff -r sees only the run
cp -a "$root" "$work/before-rejected"
upgrade
expect_status 1 'the Upgrade with a rejected config'
expect_output 'admin.tls must be a mapping with certificate and key'
expect_output 'is not a valid kioskctl config. Nothing was changed.'
diff -r --no-dereference "$work/before-rejected" "$root" || fail 'the refused Upgrade changed the Kiosk'
if grep -E '^(systemctl|openssl|pacman|install|chown|usermod)' "$work/calls"; then fail 'the refused Upgrade changed something'; fi
echo 'PASS a legacy config this release rejects stops the Upgrade before any change; the plain-HTTP Kiosk keeps running'

# --- The migration cannot write the config ----------------------------------
# A directory where the atomic write puts its temporary file makes the write
# fail after the backup: the installer stops, says so, restarts nothing and
# leaves the legacy config as it was.
legacy_root write-fails
mkdir "$root/etc/kioskctl/config.yaml.tmp"
upgrade
expect_status 1 'the Upgrade with an unwritable config'
expect_output 'Error: migrating /etc/kioskctl/config.yaml to the current schema failed.'
expect_output 'no service was restarted, so the running Agent is still the previous release.'
expect_output 'To return to the previous release instead, run scripts/rollback-0.6.sh'
cmp -s "$fixtures/config-0.6.20-http.yaml" "$root/etc/kioskctl/config.yaml" || fail 'the failed migration changed the config'
if grep -E '^(agent|systemctl) ' "$work/calls"; then fail 'the failed migration touched a service'; fi
[[ $(unit_state kioskctl-agent.service) == active ]] || fail 'the plain-HTTP Agent is no longer running'
echo 'PASS a config the migration cannot write stops the Upgrade with the state and how to recover; the config and services are left as they were'
