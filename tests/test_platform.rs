/// Regression test for Wayland display-output parsing (port of test_platform.py).
///
/// The production parser in `hardware::parse_wlr_randr_names()` extracts
/// one output name per non-empty, non-indented line (first whitespace-delimited
/// token).  The original Python test also checked `enabled`, `current_mode`,
/// `preferred`, `scale`, and `transform`, but those properties are not exposed
/// by the current Rust interface which only tracks output names.
///
/// Dropped assertions (per Roshi review, issue #33):
///   - `enabled` — Rust `outputs()` only extracts names.
///   - `current_mode` (width, height, refresh rate) — not exposed.
///   - `preferred` — not exposed.
///   - `scale` — not exposed.
///   - `transform` — not exposed.
///
/// Retained coverage: valid name extraction for the supported subset of
/// `wlr-randr` output (output names only).
use kioskctl::hardware::parse_wlr_randr_names;

const SAMPLE_OUTPUT: &str = "\
HDMI-A-1 \"Example Display\"
  Enabled: yes
  Modes:
    1920x1080 px, 60.000000 Hz (preferred, current)
    1280x720 px, 60.000000 Hz
  Position: 0,0
  Transform: normal
  Scale: 1.000000
DP-1 \"Second Display\"
  Enabled: no
  Modes:
    2560x1440 px, 59.950000 Hz (preferred)
  Transform: 90
  Scale: 1.250000
";

#[test]
fn test_parse_wlr_randr() {
    let outputs = parse_wlr_randr_names(SAMPLE_OUTPUT);
    // wlr-randr emits one token per display name line; indented lines are skipped.
    assert_eq!(outputs, vec!["HDMI-A-1", "DP-1"]);
}

#[test]
fn test_parse_wlr_randr_empty_output() {
    let outputs = parse_wlr_randr_names("");
    assert!(outputs.is_empty());
}

#[test]
fn test_parse_wlr_randr_no_outputs() {
    let outputs = parse_wlr_randr_names("  Enabled: yes\n  Scale: 1.0");
    assert!(outputs.is_empty());
}
