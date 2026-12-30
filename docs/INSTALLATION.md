# Installation — Arch Linux

Supported system is Linux x86_64/aarch64 with systemd. Rust 1.88+, a C compiler, and standard development headers are needed to build. The installer supports Arch Linux only (ADR 0001); support for other distributions is future work. It installs the runtime baseline listed below. GPU and audio packages (**Drivers**) are yours to install; see [Recommended hardware packages](#recommended-hardware-packages).

```bash
cargo test
cargo build --release
sudo ./install.sh
```

### Packages the installer installs

The installer runs `pacman --needed -Sy` for this baseline; packages that are
already installed are left alone. `./install.sh --dry-run` prints the same list
and exits without changing anything.

| Group | Packages |
|---|---|
| Kiosk runtime | `cage`, `chromium`, `wlr-randr`, `seatd` |
| Utilities | `brightnessctl`, `ca-certificates`, `curl`, `unzip` |
| Fonts | `noto-fonts`, `noto-fonts-emoji` |

The installer installs no **Drivers** (hardware-facing packages), only the
baseline above. A Fresh Install succeeds on a machine with no Driver present;
install the ones your hardware needs before or after it, as described in
[Recommended hardware packages](#recommended-hardware-packages).

### Recommended hardware packages

Every package in this section is a **Driver**: you install it yourself with
`pacman`, the installer never does. Without a GPU Driver, Chromium has no GPU
acceleration; without an audio Driver, the Kiosk has no sound or volume
control. With `audio.provider: auto`, KioskCTL controls the volume with `wpctl`,
then `pactl`, then `amixer`, whichever it finds first. Packages that are
already installed are left alone (`--needed`).

KioskCTL does not detect the hardware or install these packages automatically;
that may come in a future release. The installer and these commands are
for Arch Linux only (ADR 0001); other distributions are future work.

#### GPU and audio (every Kiosk)

```bash
sudo pacman -S --needed mesa
sudo pacman -S --needed pipewire pipewire-audio pipewire-alsa pipewire-pulse wireplumber alsa-card-profiles alsa-utils rtkit
```

| Package | When it is useful |
|---|---|
| `mesa` | Any Kiosk with a GPU. OpenGL/EGL and VA-API for the open-source Intel, AMD and other GPU drivers, which Cage and Chromium use for hardware rendering. |
| `pipewire` | Any Kiosk that plays sound. The audio server. |
| `pipewire-audio` | With `pipewire`. Its audio support (ALSA devices, Bluetooth audio). |
| `pipewire-alsa` | Sends programs that talk to ALSA directly through PipeWire. |
| `pipewire-pulse` | PulseAudio replacement, so Chromium and PulseAudio clients such as `pactl` play through PipeWire. |
| `wireplumber` | PipeWire's session manager. It picks and remembers the output device and provides `wpctl`, KioskCTL's first choice for volume control. |
| `alsa-card-profiles` | Sound card profiles PipeWire uses to set up each card's outputs. |
| `alsa-utils` | `alsamixer`, `amixer` and `speaker-test` for checking a sound card by hand. `amixer` is KioskCTL's last fallback for volume control. |
| `rtkit` | Lets PipeWire run with real-time priority, which avoids crackling and drop-outs under load. |

#### Intel

```bash
sudo pacman -S --needed intel-media-driver vulkan-intel sof-firmware linux-firmware
```

| Package | When it is useful |
|---|---|
| `intel-media-driver` | Intel GPUs from Broadwell (5th generation) on. VA-API hardware video decoding in Chromium. |
| `vulkan-intel` | Intel GPUs. The Vulkan driver, for Chromium and programs that use Vulkan. |
| `sof-firmware` | Many Intel laptops, mini PCs and tablets, whose audio uses Sound Open Firmware. Without it these devices often have no sound card at all. |
| `linux-firmware` | Firmware for Intel (and AMD) GPUs, Wi-Fi and Bluetooth. Usually installed with the kernel when Arch is set up; install it if it is missing. |

#### AMD

```bash
sudo pacman -S --needed vulkan-radeon
```

| Package | When it is useful |
|---|---|
| `vulkan-radeon` | AMD GPUs. The Vulkan driver (RADV), for Chromium and programs that use Vulkan. |

VA-API hardware video decoding on AMD GPUs comes from `mesa`, already listed in
[GPU and audio](#gpu-and-audio-every-kiosk); there is no separate AMD package
for it.

AMD GPUs also need the `linux-firmware-amdgpu` firmware. It is included in the
`linux-firmware` metapackage (see [Intel](#intel)), which is usually installed
with the kernel.

#### What `kioskctl doctor` reports

`kioskctl doctor` checks for a GPU Driver (`gpu-driver`) and an audio Driver
(`audio-driver`). When one is missing it reports a warning whose `message` ends
with the fix command, naming only the missing packages; the command is also
in the check's `fix` field. For example:

```text
GPU Driver missing: mesa not installed. Fix: sudo pacman -S --needed mesa
```

The packages it checks are the ones in
[GPU and audio](#gpu-and-audio-every-kiosk); it does not check the Intel or
AMD packages. A provider such as `mesa-git` counts as installed. With no GPU
render node (`/dev/dri/renderD*`), the GPU check says so instead of naming a
package: look at the hardware, the kernel module and firmware. On a
distribution other than Arch, or when the OS release or the package query
cannot be read, the GPU check says to install a Mesa provider and the audio
check a PipeWire provider, instead of printing a `pacman` command.

Each missing Driver counts toward the `warnings` total in the summary, and
doctor still exits 0. Doctor never installs anything: the only package command
the Driver checks run is the read-only `pacman -T` query.

To install a CI-built binary: `KIOSKCTL_BINARY=/path/to/kioskctl sudo -E ./install.sh`.
In this mode the installer takes the companion files (`examples/`, `scripts/`,
`systemd/`, `web/`) from the directory that contains `install.sh`, so run it
from a checkout or an unpacked release bundle.

Before it changes any account or file, the installer checks that the binary
runs (`kioskctl --version`), that every companion file is present, and that the
config is valid. A failed check exits non-zero and changes nothing.

The installer creates the `kiosk` account/group and deploys:

| Path | Owner | Mode |
|---|---|---|
| `/usr/local/bin/kioskctl` | `root:root` | 0755 |
| `/opt/kioskctl/web/{index.html,app.js,style.css}` | `root:root` | 0644 |
| `/opt/kioskctl/scripts/kioskctl-session` | `root:root` | 0755 |
| `/etc/systemd/system/kioskctl-{agent,browser}.service` | `root:root` | 0644 |
| `/etc/kioskctl/config.yaml` (only when absent) | `root:kiosk` | 0640 |
| `/etc/kioskctl/tls/` (`server.crt` + `server.key`, generated only when both are absent) | `root:kiosk` | 0700 |
| Browser profile, `browser.user_data_dir` (default `/var/lib/kioskctl/chromium`) | `kiosk:kiosk` | 0700 |
| Screensaver images, `screensaver.image_dir` (default `/var/lib/kioskctl/screensaver`) | `kiosk:kiosk` | 0755 |

Only those two state directories belong to the `kiosk` account, and only the
directories themselves change owner (no recursive chown). Config, TLS material
and application files stay root-owned. A configured profile or screensaver
path must be a subdirectory of `/var/lib/kioskctl` (not `plugins/`) or of
`/var/lib/kiosk`, reached without symlinks; any other path stops the install
before anything is changed. The installer also stops, unchanged, if
`kioskctl print-config` cannot read the config. The installer rewrites an
existing config only on an Upgrade or migration, to bring it to the current
schema, and only after it has backed the config up; see
[Rerunning and upgrading](#rerunning-and-upgrading).

### Rerunning and upgrading

Rerunning the installer is safe. It compares the SHA-256 checksums of the
binary, web assets, session script and both systemd units in the bundle with
the installed files:

- **Unchanged rerun:** all checksums match and the config, the TLS pair and
  the Browser profile and screensaver directories are in place. The installer
  deploys nothing, makes no config backup, leaves the account, TLS material and
  data alone, and restarts no service. It prints `Unchanged rerun: …`. With
  `--activate` it still turns on kiosk mode and starts the Browser. The one
  exception is the obsolete tty1 autologin drop-in: if it is still installed,
  the rerun removes it and runs `systemctl daemon-reload` (see
  [Session](#session)).
- **Upgrade:** any checksum differs. A missing config, TLS pair, profile or
  screensaver directory is handled the same way. The installer redeploys the files and units,
  migrates the config to the current schema if it is older (`kioskctl
  migrate-config`, see
  [Upgrading a plain-HTTP install to HTTPS](#upgrading-a-plain-http-install-to-https)),
  validates it, runs `systemctl daemon-reload`, restarts the Agent, and
  restarts the Browser only if it is running (`systemctl try-restart`), so the
  enabled/disabled choice stays as it was.

To be able to roll an Upgrade back, save a snapshot first; see
[Rolling back an Upgrade](#rolling-back-an-upgrade).

Before an Upgrade or a Legacy Account migration, the installer copies
`/etc/kioskctl/config.yaml` to `config.yaml.backup-<timestamp>` only when the
config differs from the newest existing backup of that form (other file names
are ignored). A config you have not edited
since the last backup gets no new backup.

The TLS pair `/etc/kioskctl/tls/server.crt` and `server.key` is generated
(self-signed) only when both files are absent. An existing complete pair,
including one you supplied, is kept byte for byte, with its owner and mode. If
only one of the two files exists, the installer stops before it changes
anything and names the missing file: restore it, or move the lone file aside to
get a new self-signed pair. Every run that gets this far prints the
certificate's SHA-256 fingerprint; see
[Management API and UI over HTTPS](#management-api-and-ui-over-https).

### Migrating from the Legacy Account

If the Kiosk has the legacy `kioskctl` account and no `kiosk` account, the
installer renames it in place, in this order, and prints each step:

1. Stops the running `kioskctl-agent` and `kioskctl-browser` units and checks
   that both are inactive.
2. Renames the user and group to `kiosk` with `usermod -l` / `groupmod -n`.
   The numeric UID and GID and the supplementary group memberships stay the
   same, so every file the old account owned now belongs to `kiosk`.
3. Sets the account home to `/var/lib/kiosk` (a new `kiosk` 0700 directory)
   and moves the per-user settings there: the hidden entries of the old home,
   such as `.config`, `.local/state` (saved audio device) and `.pki`. The old
   home `/var/lib/kioskctl` is also the data directory, so the rest of it is
   **not** moved: the Browser profile, screensaver images and plugin data stay
   where the config points. Moved entries keep their owner.
4. Deploys the new files and units, removes the obsolete tty1 autologin
   drop-in if it is the unchanged file from 0.3–0.5 (see [Session](#session)),
   runs `systemctl daemon-reload`, and starts the Agent, plus the Browser if it
   was running before. That drop-in would otherwise make `getty@tty1` try to
   log in the `kioskctl` account, which no longer exists after the rename.

Before it stops anything, the installer checks that the rename can work: the
`kioskctl` account's primary group must be the `kioskctl` group, no `kiosk`
group may exist, and `/var/lib/kiosk` must not exist yet. If both the `kiosk` and `kioskctl` accounts exist,
it stops without changing anything.

If a stop, start or any step in between fails, the installer exits non-zero
and prints the state of the Kiosk (for example, "nothing was renamed"), the
units that were running before, and how to recover.

### Uninstalling

The release directory has `uninstall.sh`; it runs `scripts/uninstall.sh`, which
the release supporting-files tarball also contains. Run either as root from the
unpacked bundle:

```bash
sudo ./uninstall.sh            # or: sudo scripts/uninstall.sh
```

It stops and disables `kioskctl-agent.service` and `kioskctl-browser.service`,
checks that both are inactive, then removes **only** these seven files that the
installer deployed, and runs `systemctl daemon-reload`:

- `/usr/local/bin/kioskctl`
- `/opt/kioskctl/web/{index.html,app.js,style.css}` and
  `/opt/kioskctl/scripts/kioskctl-session`
- `/etc/systemd/system/kioskctl-{agent,browser}.service`

`/opt/kioskctl` and its `web/` and `scripts/` directories are removed only when
they are empty; files you added there are kept, and the uninstaller says so.

It keeps `/etc/kioskctl` (config, TLS pair and config backups),
`/var/lib/kioskctl` (Browser profile, screensaver images, plugin data), the
Kiosk Account (`kiosk`) and its home `/var/lib/kiosk`, rollback snapshots in
`/opt/kioskctl.replaced-<timestamp>` (named in its output), and the installed
packages (it never calls `pacman`). No other unit or file is touched, including
units and tools of your own that share the `kioskctl-` prefix. Running
`install.sh` again later reuses the kept config and TLS pair. To remove the rest
by hand:

```bash
sudo rm -r /etc/kioskctl /var/lib/kioskctl /var/lib/kiosk
sudo userdel kiosk
getent group kiosk && sudo groupdel kiosk   # if userdel left the group
```

If the stop fails or a unit is still running afterwards, the uninstaller exits
non-zero before it removes any file. Unknown arguments, or running it without
root, also exit non-zero with nothing changed. A second run finds nothing to
remove and exits 0.

### Rolling back an Upgrade

`scripts/rollback-0.6.sh` (in the release directory and the tarball) returns a
Kiosk to a deployment saved before an Upgrade. The installer does not save one
for you: take the snapshot yourself, from the new release's directory, before
you run its installer. Releases older than this one have no `--save`, so use
the new release's script.

```bash
cd kioskctl-<new version>
sudo mkdir -p /var/backups
sudo scripts/rollback-0.6.sh --save /var/backups/kioskctl-before-upgrade
sudo ./install.sh
# to go back:
sudo scripts/rollback-0.6.sh /var/backups/kioskctl-before-upgrade
```

A snapshot holds the deployed files at their paths below the directory
(`usr/local/bin/kioskctl`, `opt/kioskctl/web/…`,
`opt/kioskctl/scripts/kioskctl-session`,
`etc/systemd/system/kioskctl-{agent,browser}.service`) and a `SHA256SUMS` that
lists exactly those files. `--save` needs root, a new directory (its parent
must exist) and a complete installed deployment; otherwise it writes nothing.

The rollback copies the snapshot to a private directory under `/tmp` (or
`$TMPDIR`) and checks that copy before it stops or changes anything, so the
files it checked are the files it restores. It exits non-zero with
`Nothing was changed.` when:

- it is not run as root, or the Kiosk Account (`kiosk`) does not exist (run
  `install.sh` first);
- no directory is given, there is more than one, `--save` is not the first
  argument, or an option is unknown;
- the directory is missing, has no `SHA256SUMS` (for example an old
  `/opt/kioskctl.backup-<timestamp>` copy), or is `/`;
- `SHA256SUMS` misses a file, lists another path or a path twice, or a file does
  not match its checksum;
- a file in the snapshot is a symlink or is reached through one;
- the saved `kioskctl` is not executable, `kioskctl --version` fails, or it
  rejects `/etc/kioskctl/config.yaml`. In that case restore the
  `config.yaml.backup-<timestamp>` that matches the older release first. This
  is always the case after an Upgrade that migrated the config to a newer
  schema, for example from plain HTTP to HTTPS; see
  [Rolling back to plain HTTP](#rolling-back-to-plain-http).

Then it stops the KioskCTL units that are not inactive and checks that they
are, copies the replaced deployment to `/opt/kioskctl.replaced-<timestamp>`
(itself a snapshot, so `rollback-0.6.sh /opt/kioskctl.replaced-<timestamp>`
returns to it), restores the saved files as `root:root` with the installer's
modes (missing directories are created 0755), runs `systemctl daemon-reload`
and starts the units that were active before. A Browser that was not running
stays stopped. When the installed deployment is incomplete, for example after
an uninstall, no copy is kept and a warning says so. A failed stop exits
non-zero before any file changes; a failed reload or start exits non-zero with
the state and how to recover.

The rollback does not change which units are enabled: the units of every 0.6
release are `WantedBy=multi-user.target`, so the existing enable links still
apply.

A rollback never touches `/etc/kioskctl` (config, TLS pair, backups),
`/var/lib/kioskctl` or the accounts. It restores a deployment made by this
installer only: a v0.5.2 install (the Python agent and the Legacy Account) cannot
be restored with it.

### Upgrading a plain-HTTP install to HTTPS

Releases before the HTTPS-only Agent served the Management API and UI over
plain HTTP. Their config is schema 12 (`version: 12`, and their
`kioskctl check-config` prints `configuration is valid (schema 12)`). This
release serves them over HTTPS only and uses schema 13.
Upgrading such a Kiosk needs no new settings: the Agent keeps its
`admin.host` and `admin.port`, and the Admin Token stays the same.

1. From the new release's directory, save a rollback snapshot, then run its
   installer:

   ```bash
   cd kioskctl-<new version>
   sudo mkdir -p /var/backups
   sudo scripts/rollback-0.6.sh --save /var/backups/kioskctl-before-https
   sudo ./install.sh
   ```

2. The installer then does the following, in this order:
   - It checks, with the new binary, that the config is valid. If it is not,
     the installer stops with `Nothing was changed.`, and the plain-HTTP Kiosk
     keeps running as it was.
   - It backs up the config to `config.yaml.backup-<timestamp>` and prints the
     name (`Backed up the config to …`).
   - It keeps an existing pair in `/etc/kioskctl/tls`. 0.6 installers already
     generated one, which the plain-HTTP Agent did not use. If there is no
     pair, the installer generates a self-signed one. A pair from a 0.6
     installer was made valid for 365 days. It is kept as it is even when it
     has expired: the installer then warns and carries on with the Upgrade,
     and does not replace the certificate or key itself, so a fingerprint you
     pinned does not change without you knowing:

     ```text
     Warning: the existing TLS certificate /etc/kioskctl/tls/server.crt expired on Jan  1 00:00:00 2026 GMT. It and /etc/kioskctl/tls/server.key are kept unchanged and the installer continues, but browsers and clients that check its dates may refuse it. To replace it, see "Replacing an expired TLS certificate" in docs/INSTALLATION.md.
     ```

     To get a new pair, see
     [Replacing an expired TLS certificate](#replacing-an-expired-tls-certificate).
   - It migrates the config to schema 13 and prints:

     ```text
     Migrated /etc/kioskctl/config.yaml from schema 12 to schema 13; admin.host, admin.port and the Admin Token are unchanged
     ```

     The migrated file has `version: 13` and an empty `admin.tls`, so the
     generated pair is used. Every value you set is kept, and settings the
     file leaves out stay out, so their defaults keep applying. Comments and
     the key order are not kept (keys are written in alphabetical order, as
     when the Management UI saves the config), but the backup still has them. The file keeps its owner and
     mode and is replaced atomically. The installer then prints the command
     that restores the backup, which a rollback needs (see below):

     ```text
     Releases before this schema reject the migrated config. To roll back to one with scripts/rollback-0.6.sh, first restore its config: sudo cp -a /etc/kioskctl/config.yaml.backup-<timestamp> /etc/kioskctl/config.yaml
     ```
   - It checks the migrated config (`configuration is valid (schema 13)`),
     restarts the Agent and prints the certificate fingerprint.

3. Point your clients at `https://KIOSK-IP:<admin.port>` instead of
   `http://…`, on the same port, and pin the fingerprint (see
   [Management API and UI over HTTPS](#management-api-and-ui-over-https)). Use
   the same Admin Token. The old `http://KIOSK-IP:<port>` URL now gets no
   response from the LAN. The kiosk Browser still loads the UI over loopback.
   If `browser.url` points at the Agent through a LAN address over `http://`,
   change it to `http://127.0.0.1:<admin.port>`.

The installer also migrates an older config during a
[Legacy Account migration](#migrating-from-the-legacy-account), which has no
rollback. `sudo kioskctl migrate-config` does the same migration by hand. It rewrites
`/etc/kioskctl/config.yaml` only when the file's schema is older, and leaves a
current file untouched (`… is already at schema 13; it was not changed`). A
config it cannot migrate (invalid, or newer than the binary) stays as it is,
and the command exits non-zero.

#### Rolling back to plain HTTP

A plain-HTTP release's binary accepts schema 12 at most. While the migrated
config is in place, the rollback therefore stops before it changes anything:

```text
Error: the saved kioskctl rejects /etc/kioskctl/config.yaml. Restore the /etc/kioskctl/config.yaml.backup-<timestamp> that matches that release first, then rerun. Nothing was changed.
```

Put back the backup the Upgrade made, then roll back. The Upgrade printed the
exact `sudo cp -a …` command; the backup is also the file named in its
`Backed up the config to …` (or `Config unchanged since the backup …`) line:

```bash
sudo cp -a /etc/kioskctl/config.yaml.backup-<timestamp> /etc/kioskctl/config.yaml
sudo scripts/rollback-0.6.sh /var/backups/kioskctl-before-https
```

The rollback restores the saved release's binary, web assets, session script and units,
then starts the Agent (and the Browser, if it was running). The Agent serves
plain HTTP again, on the same port and with the same Admin Token. Settings you
changed after the Upgrade are not in the backup. The TLS pair stays in
`/etc/kioskctl/tls`, where the rollback does not touch it, and the next
Upgrade uses it again. To go back to HTTPS, rerun the new release's
installer: it migrates the config again.

### Management API and UI over HTTPS

The Agent serves the Management API and UI over HTTPS only, on
`admin.host`:`admin.port` (default `0.0.0.0:2324`), with the pair in
`/etc/kioskctl/tls/`, or your own certificate and key when `admin.tls` is set
(see [TLS certificate and key](CONFIGURATION.md#tls-certificate-and-key)). The
fingerprint steps below are for the generated self-signed pair. The Admin Token is still required on every `/api` route
except `/api/health`.

- **From the LAN:** use `https://KIOSK-IP:2324`. The certificate is
  self-signed, so browsers warn. Pin it instead: the installer prints

  ```text
  TLS certificate SHA-256 fingerprint (pin this in your browser or client): AB:CD:…
  ```

  and the Agent prints the same fingerprint to its journal when it starts
  (`journalctl -u kioskctl-agent | grep fingerprint`). Accept the certificate
  only when the fingerprint your browser shows matches. You can also read it
  with `sudo openssl x509 -noout -fingerprint -sha256 -in /etc/kioskctl/tls/server.crt`.
  Plain-HTTP connections from the LAN are closed without a response; the Agent
  never falls back to HTTP.
- **On the Kiosk itself:** plain HTTP is served to loopback clients only, so
  the kiosk Browser can show the UI at `http://127.0.0.1:2324` and local tools
  can use `curl http://127.0.0.1:2324/...`. HTTPS also works on loopback.
- **Missing or invalid TLS pair:** the Agent does not start. It exits with an
  error that names the file and the problem (cannot be read, no PEM
  certificate, no usable PEM private key, or a certificate and key that do not
  belong together), for example:

  ```text
  Error: TLS certificate /etc/kioskctl/tls/server.crt cannot be read. The Agent serves the Management API over HTTPS only and does not start without a valid certificate and key
  ```

  Check `journalctl -u kioskctl-agent`, restore the pair, or move both files
  aside and rerun the installer to generate a new self-signed pair. A pair
  configured in `admin.tls` is checked the same way, and the Agent does not
  fall back to the generated pair when it fails; fix the files or empty both
  settings.

#### Replacing an expired TLS certificate

The installer never replaces an existing pair, even an expired one, because a
new pair has a new fingerprint. When `/etc/kioskctl/tls/server.crt` has
expired, an Upgrade or migration prints a warning (`Warning: the existing TLS
certificate … expired on …`) and carries on; the Agent still starts and serves
the expired certificate. To check the date yourself:

```bash
sudo openssl x509 -noout -enddate -in /etc/kioskctl/tls/server.crt
```

To replace the generated self-signed pair:

1. Move both files aside (the installer only looks for `server.crt` and
   `server.key`, so the old pair stays at hand):

   ```bash
   sudo mv /etc/kioskctl/tls/server.crt /etc/kioskctl/tls/server.crt.expired
   sudo mv /etc/kioskctl/tls/server.key /etc/kioskctl/tls/server.key.expired
   ```

2. Rerun the installer from the release directory (`sudo ./install.sh`). It
   generates a new self-signed pair (valid for 365 days), restarts the Agent
   and prints the new fingerprint:

   ```text
   Generating a self-signed TLS pair in /etc/kioskctl/tls…
   TLS certificate SHA-256 fingerprint (pin this in your browser or client): …
   ```

3. Pin the new fingerprint in your browsers and clients in place of the old
   one. Once they work, delete the `.expired` files.

To serve a certificate from a CA you already trust instead, set
`admin.tls` (see [TLS certificate and key](CONFIGURATION.md#tls-certificate-and-key))
and restart the Agent. The installer checks only the generated pair's dates,
not a pair named in `admin.tls`.

### Install target

The install target is fixed at `/opt/kioskctl`, because the systemd units
hard-code it. Setting `KIOSKCTL_TARGET` to anything else makes the installer
exit with an error before it changes anything. Custom targets are a planned
feature.

### Activating the kiosk

A Fresh Install (neither the `kiosk` account nor the Legacy Account exists)
starts the Agent, but leaves kiosk mode off and the Browser unit not enabled
or started, so you can configure the Kiosk first. The installer prints the
command that turns it on:

```bash
sudo kioskctl enable && sudo systemctl enable --now kioskctl-browser.service
```

To do it in one step, run `sudo ./install.sh --activate`. That enables and
starts SeatD (`seatd.service`), then enables kiosk mode, then enables and
starts the Browser. If SeatD cannot be enabled or started, the installer stops
with an error naming `seatd.service` and leaves kiosk mode and the Browser as
they were. Without `--activate`, the installer does not enable or start SeatD,
and a rerun or Upgrade never changes the enabled/disabled choice.

### Xwayland

The Browser runs Chromium as a native Wayland client, so it does not need
Xwayland. Install `xorg-xwayland` (`sudo pacman -S xorg-xwayland`) when a
Launcher App is an X11-only program, or to silence Cage's harmless
missing-Xwayland error in the journal. If Xwayland is missing, the installer
prints a warning and still finishes.

### Session

The Session runs only through the Browser unit, `kioskctl-browser.service`,
as the Kiosk Account (`kiosk`). Console autologin is not supported: the Kiosk
Account's shell is `nologin`, so it cannot log in on a console, and the
installer deploys no getty autologin drop-in. Use
`kioskctl enable` and the Browser unit (see
[Activating the kiosk](#activating-the-kiosk)) to start the Kiosk at boot.

KioskCTL 0.3–0.5 installed a console autologin drop-in,
`/etc/systemd/system/getty@tty1.service.d/kioskctl-autologin.conf`. Every
installer run that gets past its checks (a migration, an Upgrade, a Fresh
Install or an unchanged rerun; not `--dry-run`) removes it before
`systemctl daemon-reload`, but **only** when it is byte-for-byte the file that
release shipped. The installer prints
`Removed the obsolete tty1 autologin drop-in …`, and later runs have nothing to
remove and do not reload systemd for it. It changes nothing else in that
directory:

- A `kioskctl-autologin.conf` you have edited (any byte differs, including the
  final newline), or one that is a symlink, is kept, with a `Warning: kept …`
  line. Remove it yourself if you do not need it, then run
  `sudo systemctl daemon-reload`.
- Every other `.conf` file there is kept and listed on each run (`Kept …: not
  installed by KioskCTL`), because it still changes `getty@tty1.service`.
  Hidden files are not listed; systemd ignores them.
- Temporary `.kioskctl-autologin-*` files left by the 0.3–0.5 installer are
  not touched.
- If the drop-in matches but cannot be removed (for example, a read-only
  `/etc`), the installer prints a warning and finishes the install; remove the
  file by hand.

The installer does not restart `getty@tty1.service`; the tty1 console uses the
normal login prompt from its next start (at the latest, the next boot).

On systemd systems, the agent and browser services each create their own
runtime directory at startup. Do not manually create `/run/user/<uid>` for the
`kiosk` system account; its graphical session uses `/run/kioskctl-user`.

For a physical DRM/Wayland kiosk, install and start SeatD before the browser
service. The installer adds `kiosk` to any existing `seat`, `video`,
`render`, `input`, and `audio` groups.

```bash
# Arch Linux
sudo pacman -S seatd
sudo systemctl enable --now seatd
```

Verify with:

```bash
sudo kioskctl --config /etc/kioskctl/config.yaml check-config
sudo kioskctl doctor
systemctl status kioskctl-agent
curl http://127.0.0.1:2324/api/health
# from another machine (-k: the certificate is self-signed; pin its fingerprint)
curl -k https://KIOSK-IP:2324/api/health
```

Replace `CHANGE_ME` and restrict TCP 2324 to the administration network.
