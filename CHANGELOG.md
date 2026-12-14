# Changelog

## Unreleased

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
