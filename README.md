# kioskctl 0.6.0

`kioskctl` turns a Linux machine into a remotely managed kiosk. It launches Chromium by default and can instead launch a configured local graphical application. Version 0.6 replaces the Python agent with one Rust binary while retaining the v0.5 configuration and management UI.

## Features

- Chromium/Chrome kiosk launch and remote navigation
- Optional local/native application launcher in the same Wayland kiosk session
- Wayland display, brightness, input, touch, and audio controls
- Idle dim/off behavior and local slideshow
- MQTT and Home Assistant discovery
- Digital Signage and Immich screensavers
- Third-party plugins through a language-neutral JSON protocol
- systemd packaging, diagnostics, and upgrade rollback

## Install or upgrade

Install Rust 1.88+ and the platform packages listed in [Installation](docs/INSTALLATION.md), then:

```bash
tar -xf kioskctl-v0.6.0.tar.gz
cd kioskctl-v0.6.0
sudo ./install.sh
```

The installer preserves `/etc/kioskctl/config.yaml` and an existing TLS pair, backs up the config only when it has changed since the last backup, and validates the config. A rerun with an unchanged bundle changes nothing and restarts nothing; a changed binary, web asset, session script or unit is an Upgrade that redeploys and restarts the Agent (and the Browser, if it is running). See [Rerunning and upgrading](docs/INSTALLATION.md#rerunning-and-upgrading). Open `http://KIOSK-IP:2324` and enter the token from `admin.auth.token`.

## Uninstall

From the unpacked release directory, run `sudo ./uninstall.sh`. It is a wrapper that runs `scripts/uninstall.sh`, which the supporting-files tarball also ships, so `sudo scripts/uninstall.sh` does the same. It stops and disables the Agent and Browser units, then removes only the files the installer deployed: `/usr/local/bin/kioskctl`, the web assets and session script under `/opt/kioskctl`, and the two unit files. It keeps the config and its backups, the TLS pair, `/var/lib/kioskctl`, the `kiosk` account and its home `/var/lib/kiosk`, rollback snapshots and installed packages. See [Uninstalling](docs/INSTALLATION.md#uninstalling).

## Developer quick start

```bash
cargo test
cargo run -- --config examples/config.yaml check-config
cargo run -- --config examples/config.yaml serve
```

## Documentation

- [Architecture](docs/ARCHITECTURE.md)
- [Installation](docs/INSTALLATION.md)
- [Configuration](docs/CONFIGURATION.md)
- [Build on WSL](docs/BUILDING.md)
- [Management API](docs/API-v0.6.md)
- [Custom plugin guide](docs/PLUGINS.md)
- [Uninstalling and rolling back an Upgrade](docs/INSTALLATION.md#uninstalling)
- [Release notes](docs/RELEASE-0.6.0.md)
- [Development checkpoints](CHECKPOINTS.md)

## License

MIT. See [LICENSE](LICENSE).
