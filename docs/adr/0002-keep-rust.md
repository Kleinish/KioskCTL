# Keep Rust for the kioskctl agent

0.6 replaced the Python agent with a single Rust binary. We keep Rust instead of returning to Python or rewriting. The single static-ish binary, Tokio/Axum service and the language-neutral plugin protocol (plugins are separate executables, with no Rust ABI) already work, and a rewrite would cost more than it returns.
