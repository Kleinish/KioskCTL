# KioskCTL

`kioskctl` turns an Arch Linux machine into a remotely managed kiosk. It runs Chromium full screen in a Cage (Wayland) session, or a configured local graphical application instead, and lets an operator control the machine over the network. Since 0.6 it is one Rust binary (current version 0.6.20) that keeps the v0.5 configuration and management UI.

## Features

- Chromium kiosk launch and remote navigation
- Optional local/native application launcher in the same Wayland kiosk session
- Wayland display, brightness, input, touch, and audio controls
- Idle dim/off behavior and local slideshow
- MQTT and Home Assistant discovery
- Digital Signage and Immich screensavers
- Third-party plugins through a language-neutral JSON protocol
- `kioskctl doctor` diagnostics, including warnings for missing GPU and audio Drivers
- systemd packaging, repeatable installer reruns, uninstall, and Upgrade rollback

## Requirements

- Arch Linux (the installer supports Arch only; see [ADR 0001](docs/adr/0001-arch-linux-only.md)), x86_64 or aarch64, with systemd.
- The installer installs the runtime baseline itself: `cage`, `chromium`, `wlr-randr`, `seatd`, a few utilities and the Noto fonts. `sudo ./install.sh --dry-run` prints that list and changes nothing.
- GPU and audio packages (**Drivers**, such as `mesa` and PipeWire) are yours to install. See [Recommended hardware packages](docs/INSTALLATION.md#recommended-hardware-packages).

## Install or upgrade

`install.sh` downloads the prebuilt binary and supporting files for the latest Forgejo release (or `--version=TAG`), checks the binary against the release `SHA256SUMS`, then installs:

```bash
sudo ./install.sh
```

To install a binary you built yourself (or one from CI), point the installer at it. The companion files (`examples/`, `scripts/`, `systemd/`, `web/`) are then taken from the directory that holds `install.sh`, so run it from a checkout or an unpacked release bundle:

```bash
cargo build --release
KIOSKCTL_BINARY=target/release/kioskctl sudo -E ./install.sh
```

A Fresh Install starts the Agent but leaves kiosk mode off and the Browser stopped, so you can configure the Kiosk first. It prints the command that turns it on; `sudo ./install.sh --activate` does it in one step. See [Activating the kiosk](docs/INSTALLATION.md#activating-the-kiosk).

The installer preserves your settings in `/etc/kioskctl/config.yaml` and an existing TLS pair, backs up the config only when it has changed since the last backup, migrates the config to the current schema on an Upgrade, and validates it. A plain-HTTP install (0.6.20 or earlier) upgrades to HTTPS on the same port with the same Admin Token; see [Upgrading a plain-HTTP install to HTTPS](docs/INSTALLATION.md#upgrading-a-plain-http-install-to-https), which also covers rolling back. A rerun with an unchanged bundle changes nothing and restarts nothing; a changed binary, web asset, session script or unit is an Upgrade that redeploys and restarts the Agent (and the Browser, if it is running). A machine that still has the Legacy Account from 0.5 or earlier is migrated to the Kiosk Account (`kiosk`). See [Rerunning and upgrading](docs/INSTALLATION.md#rerunning-and-upgrading) and [Migrating from the Legacy Account](docs/INSTALLATION.md#migrating-from-the-legacy-account).

Open `https://KIOSK-IP:2324` and enter the token from `admin.auth.token`. The Agent serves the Management API and UI over HTTPS only, with the self-signed certificate the installer generates; compare the browser's certificate fingerprint with the one the installer prints before you accept it. Plain HTTP is served only over loopback, so the kiosk Browser can load the UI at `http://127.0.0.1:2324`. Replace the default token and restrict TCP 2324 to the administration network. See [Management API and UI over HTTPS](docs/INSTALLATION.md#management-api-and-ui-over-https).

Check the Kiosk with:

```bash
sudo kioskctl doctor
systemctl status kioskctl-agent
```

## Uninstall

From the checkout or unpacked release directory, run `sudo ./uninstall.sh`. It is a wrapper that runs `scripts/uninstall.sh`, which the supporting-files tarball also ships, so `sudo scripts/uninstall.sh` does the same. It stops and disables the Agent and Browser units, then removes only the files the installer deployed: `/usr/local/bin/kioskctl`, the web assets and session script under `/opt/kioskctl`, and the two unit files. It keeps the config and its backups, the TLS pair, `/var/lib/kioskctl`, the `kiosk` account and its home `/var/lib/kiosk`, rollback snapshots and installed packages. See [Uninstalling](docs/INSTALLATION.md#uninstalling).

To be able to roll an Upgrade back, save a snapshot with `sudo scripts/rollback-0.6.sh --save DIR` before you run the new installer. See [Rolling back an Upgrade](docs/INSTALLATION.md#rolling-back-an-upgrade).

## Commands

| Command | What it does |
|---|---|
| `kioskctl serve` | Run the Agent (management API and UI). The default when no command is given. |
| `kioskctl check-config` | Validate the config. |
| `kioskctl print-config` | Print the effective config with secrets redacted. |
| `kioskctl doctor` | Print diagnostics as JSON. It exits 0 even when it reports warnings. |
| `kioskctl enable` / `disable` | Turn kiosk mode on or off. |
| `kioskctl restart-kiosk` | Restart `kioskctl-browser.service`. |

Every command takes `--config PATH` (default `/etc/kioskctl/config.yaml`, or `KIOSKCTL_CONFIG`).

## Developer quick start

Use Rust 1.88+ (`rust-toolchain.toml` pins 1.88.0). `cargo test` needs bubblewrap (`bwrap`). See [Contributing](CONTRIBUTING.md) and [Building](docs/BUILDING.md).

```bash
make test     # cargo test --all-targets and the installer and maintenance harnesses
make check    # cargo fmt --check, cargo clippy -D warnings, shell syntax checks
cargo run -- --config examples/config.yaml check-config
cargo run -- --config examples/config.yaml serve
```

## Documentation

- [Installation](docs/INSTALLATION.md)
- [Configuration](docs/CONFIGURATION.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Building on Arch Linux](docs/BUILDING.md)
- [Management API](docs/API-v0.6.md)
- [Custom plugin guide](docs/PLUGINS.md)
- [Uninstalling](docs/INSTALLATION.md#uninstalling) and [rolling back an Upgrade](docs/INSTALLATION.md#rolling-back-an-upgrade)
- [Glossary](GLOSSARY.md) and [architecture decisions](docs/adr/)
- [Changelog](CHANGELOG.md)
- [Release notes for 0.6.0](docs/RELEASE-0.6.0.md)
- [Development checkpoints](CHECKPOINTS.md)

## License

MIT. See [LICENSE](LICENSE).
