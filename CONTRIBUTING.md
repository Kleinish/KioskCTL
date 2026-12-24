# Contributing

Use Rust 1.88+. Before a pull request run `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, and `cargo test --all-targets` (it needs bubblewrap, `bwrap`, like the installer harness: the doctor exit-status test runs the binary in a sandbox). Preserve API/config compatibility unless the change includes a migration and release note. Plugins use `docs/PLUGINS.md`.
