# Changelog

## Unreleased

- The packaged uninstall and rollback commands work against an installation made by the current installer. `uninstall.sh` and `scripts/uninstall.sh` (the latter also in the release tarball, where the old wrapper pointed at a missing file) stop and disable both units, check that they are inactive, and remove the binary, web assets, session script and units; `/opt/kioskctl` goes only when empty. Config, TLS pair, data, the `kiosk` account and packages are kept, no other unit is touched, a failed stop removes nothing, and errors are no longer hidden. The scripts are now executable.
- **Breaking:** `scripts/rollback-0.6.sh` takes a snapshot made with `scripts/rollback-0.6.sh --save DIR` before an Upgrade (binary, web assets, session script, units and a `SHA256SUMS`), instead of an `/opt/kioskctl.backup-<timestamp>` copy, which the installer no longer makes. It checks the snapshot, the saved binary and the current config before it stops anything, keeps the replaced deployment in `/opt/kioskctl.replaced-<timestamp>`, restores the files, reloads systemd and starts only the units that were running. Config, TLS pair, data and accounts are left alone.
- Added `tests/test_maintenance_harness.sh` (run by `make test` and CI): it runs both commands from a staged release directory and from the release tarball against fake roots made by the current installer.

- The default `system.session_service` is now `kioskctl-browser.service` (was `getty@tty1.service`) in the built-in defaults and `examples/config.yaml`, so a config that omits the setting names the unit that runs the Browser. An explicit value is preserved in the effective config, existing configs are not rewritten, and `system.tty` is unchanged. No code reads this key yet: the Agent always controls `kioskctl-browser.service`, so runtime behaviour does not change.
- **Breaking:** the installer no longer installs Drivers. `mesa` and the audio stack (`pipewire`, `pipewire-audio`, `pipewire-alsa`, `pipewire-pulse`, `wireplumber`, `alsa-card-profiles`, `alsa-utils`, `rtkit`) left the runtime package list; install the GPU and audio packages for your hardware yourself. The installer still installs cage, chromium, wlr-randr, seatd, the utilities and the fonts, and a Fresh Install succeeds with no Driver present.
- `install.sh --dry-run` now only prints the package list and exits 0. Before, it printed the list and then carried on with a full install (account, files, TLS, Agent start).
- **Breaking:** Removed the getty autologin template (`systemd/getty@tty1.service.d/kioskctl-autologin.conf`) and the unused tty1 login profile (`scripts/kioskctl-bash-profile`). Neither is shipped in the release bundle any more. Console autologin is not supported: the Kiosk Account (`kiosk`) uses `nologin`, and the Session runs only through `kioskctl-browser.service`. `scripts/matrix-smoke.sh` now reports that unit instead of `getty@tty1.service`.
- Added an audit test (`tests/legacy_account_audit.rs`) that fails when live code or docs name the Legacy Account (`kioskctl` as a system account) outside migration and conflict handling, and a test that `kioskctl doctor` keeps a passing `kiosk-user` check for `kiosk`.
- Installer reruns are repeatable. When the checksums of the installed binary, web assets, session script and units match the bundle, a rerun deploys nothing, makes no backup and restarts no service. Any difference is an Upgrade: the files are redeployed, `daemon-reload` runs, the Agent restarts, and the Browser restarts only if it is running.
- The config is backed up before an Upgrade or migration only when it differs from the newest backup.
- **Breaking:** the installer no longer replaces the TLS pair on every run. `/etc/kioskctl/tls/server.{crt,key}` are generated only when both are absent; an existing pair is kept. If only one of the two exists, the installer stops before any change with an error naming the missing file.
- `kioskctl doctor` (and the Diagnostics panel) has a `gpu-driver` check. With a GPU render node present but no GPU Driver installed, it reports a warning with a fix command: on Arch and Arch Linux ARM, `sudo pacman -S --needed mesa`. A provider such as `mesa-git` counts as installed. On other distributions, or when the OS release or the package query cannot be read, it says to install a Mesa provider. With no render node it reports that instead of naming a package. The only command the check runs is the read-only `pacman -T` (5 s limit); doctor never installs anything. The warning counts toward `summary.warnings`, and doctor still exits 0.
- Legacy Account migration is ordered and verified: the installer stops the units and checks that they are inactive, renames `kioskctl` to `kiosk` in place (same UID, GID and supplementary groups), moves the home settings (hidden entries) to `/var/lib/kiosk`, deploys the new files and units, runs `daemon-reload`, then starts the Agent and any Browser that was running. A failed stop, start or step in between no longer goes unnoticed: the installer exits non-zero and prints the Kiosk's state and how to recover. The data in `/var/lib/kioskctl` (Browser profile, screensaver images, plugin data) is not moved.
- The installer deploys the complete application: binary, session script, web assets (index, script, stylesheet), systemd units and the default config. In local-binary mode it reads them from beside `install.sh`. It validates the binary, companion files and config before it changes any account or file.
- The installer creates the configured Browser profile directory (default `/var/lib/kioskctl/chromium`) as `kiosk:kiosk` 0700 and the screensaver image directory as `kiosk:kiosk`. Config, TLS material and application files stay root-owned.
- **Breaking:** A configured `browser.user_data_dir` or `screensaver.image_dir` must now be under `/var/lib/kioskctl/` (not `plugins/`) or `/var/lib/kiosk/`, reached without symlinks. Any other path stops the install before any change.
- **Breaking:** A Fresh Install no longer starts the Browser. It prints the enable command, or use `install.sh --activate`. Reruns and Upgrades keep the existing enabled/disabled choice.
- A non-default `KIOSKCTL_TARGET` is rejected before any change. A missing Xwayland produces a warning only.
- Added `launcher` configuration for running a native/local graphical application in the kiosk session instead of Chromium.
- Removed an unused `uuid` dependency so Rust 1.88 builds do not resolve a newer unsupported release.
- Applied saved display transform and scale through `wlr-randr` when using the Display & Input settings.
- **Breaking:** Renamed the dedicated system account from `kioskctl` to `kiosk` (user, group, home `/var/lib/kiosk`). The `kioskctl` binary, systemd unit names (`kioskctl-agent`, `kioskctl-browser`), config path (`/etc/kioskctl`), and doctor check ID (`kiosk-user`) are unchanged.
  - See `docs/archive/releases/MIGRATION-kioskctl-to-kiosk.md` for the migration procedure.
- **Breaking:** kioskctl is now Arch Linux only. Removed all OpenRC service files and non-Arch platform references. The installer rejects non-Arch hosts with a clear error message.

## 0.6.0 — release candidate worktree

- Replaced the Python management-agent foundation with a Tokio/Axum Rust crate.
- Added schema-11 migration, atomic config saves, secret redaction, and constant-time API authentication.
- Added an external JSON-RPC plugin protocol and sample Rust plugin.
- Retained the v0.5.2 management UI and compatibility route names.
- Added systemd packaging, rollback, CI, cross-architecture release jobs, and operator/developer documentation.

See `docs/RELEASE-0.6.0.md` and `CHECKPOINTS.md` for validation still required before the final tag.
