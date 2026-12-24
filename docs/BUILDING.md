# Building kioskctl on Arch Linux

Build on Arch Linux. The project requires Rust 1.88 or newer.

## One-time workstation setup

```bash
sudo pacman -S --needed base-devel pkg-config curl git
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
source "$HOME/.cargo/env"
rustup toolchain install 1.88.0
rustup default 1.88.0
rustup target add x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu
```

Confirm the setup:

```bash
rustc --version
cargo --version
```

## Build

From the repository root:

```bash
cargo build --release
```

The resulting binary is at:

```text
target/release/kioskctl
```

## Prepare a release directory

```bash
mkdir -p dist
cp target/release/kioskctl dist/
cp -a install.sh uninstall.sh systemd scripts web examples docs README.md LICENSE CHANGELOG.md dist/
```

The release directory then also holds the maintenance commands: `uninstall.sh`
(which runs `scripts/uninstall.sh`) and `scripts/rollback-0.6.sh`. The release
supporting-files tarball contains `scripts/`, so both commands ship there too.
See [Uninstalling](INSTALLATION.md#uninstalling) and
[Rolling back an Upgrade](INSTALLATION.md#rolling-back-an-upgrade).

The Rust binary is only the management agent. Each kiosk still needs its native packages and session dependencies: Cage, Chromium when using the browser launcher, SeatD, and the systemd service files. Use `install.sh` from the release directory on the target host.

To install a prebuilt binary without Rust or Cargo on the kiosk, copy the matching file into the release directory and pass its path explicitly:

```bash
sudo KIOSKCTL_BINARY="$PWD/dist/kioskctl" ./install.sh
```

## Optional: build the native application variant

No different Rust binary is needed. Deploy the same `kioskctl` binary, then configure the kiosk to launch your application:

```yaml
launcher:
  command: /opt/my-kiosk-app/my-kiosk-app
  args: ["--fullscreen"]
  working_directory: /opt/my-kiosk-app
```

Leave `launcher.command` empty to launch Chromium.
