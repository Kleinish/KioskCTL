/// Regression tests ported from tests/test_hotfix.py.
///
/// Only the tests that exercise files still present in the Rust codebase were
/// ported; the rest are documented as dropped in the PR.

#[test]
fn test_session_does_not_preseed_wayland_display() {
    let session = std::fs::read_to_string("scripts/kioskctl-session")
        .expect("scripts/kioskctl-session must exist");
    // The session script must NOT preseed or override WAYLAND_DISPLAY
    // (the compositor sets it).  A stale pre-seeded value would force
    // Cage's client onto the wrong display.
    assert!(
        !session.contains("export WAYLAND_DISPLAY="),
        "session script must NOT contain 'export WAYLAND_DISPLAY=' (the compositor sets it)"
    );
}

/// Verify the session script still invokes Cage with the portable
/// pass-through separator (`--`) — the behaviour the original Python
/// test `test_launcher_uses_portable_cage_flags` validated in the
/// deleted `kioskctl/launcher.py`.  The session script is the current
/// supported entry point for launching Cage, so its invocation must
/// be tested.
#[test]
fn test_session_uses_portable_cage_flags() {
    let session = std::fs::read_to_string("scripts/kioskctl-session")
        .expect("scripts/kioskctl-session must exist");
    // Cage must be launched with `--` (end-of-options marker that
    // passes all following args verbatim).
    assert!(
        session.contains("cage --"),
        "session script must invoke Cage with portable pass-through flags (--)"
    );
}
