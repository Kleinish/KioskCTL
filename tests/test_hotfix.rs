/// Regression tests ported from tests/test_hotfix.py.
///
/// Only the tests that exercise files still present in the Rust codebase were
/// ported; the rest are documented as dropped in the PR.

#[test]
fn test_session_does_not_preseed_wayland_display() {
    let session = std::fs::read_to_string("scripts/kioskctl-session")
        .expect("scripts/kioskctl-session must exist");
    // The session script must NOT preseed WAYLAND_DISPLAY (the compositor sets it).
    assert!(
        !session.contains("export WAYLAND_DISPLAY="),
        "session script must NOT contain 'export WAYLAND_DISPLAY='"
    );
}

#[test]
fn test_versions_are_synchronized() {
    let cargo_toml = std::fs::read_to_string("Cargo.toml").expect("Cargo.toml must exist");
    let index_html = std::fs::read_to_string("web/index.html").expect("web/index.html must exist");

    // Extract the version from Cargo.toml
    let version = cargo_toml
        .lines()
        .find_map(|line| {
            line.strip_prefix("version = \"")
                .and_then(|s| s.strip_suffix('"'))
        })
        .expect("Cargo.toml must contain a version field");

    // The version string from Cargo.toml must appear in the HTML.
    // HTML may use a display suffix (e.g. "v0.6.0") but the bare version
    // must be present in the page.
    assert!(
        index_html.contains(version),
        "web/index.html must contain the version from Cargo.toml ({version})"
    );
}
