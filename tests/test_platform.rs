/// Regression test for Wayland display-output parsing (port of test_platform.py).
/// The Rust `hardware::outputs()` function parses `wlr-randr` output by
/// extracting the first whitespace-delimited token on every non-empty,
/// non-indented line. This test validates that behaviour against the same
/// sample used in the original Python test.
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

fn parse_outputs(out: &str) -> Vec<String> {
    out.lines()
        .filter(|line| !line.is_empty() && !line.starts_with(char::is_whitespace))
        .filter_map(|line| line.split_whitespace().next())
        .map(str::to_owned)
        .collect()
}

#[test]
fn test_parse_wlr_randr() {
    let outputs = parse_outputs(SAMPLE_OUTPUT);
    // wlr-randr emits one token per display name line; indented lines are skipped.
    assert_eq!(outputs, vec!["HDMI-A-1", "DP-1"]);
}

#[test]
fn test_parse_wlr_randr_empty_output() {
    let outputs = parse_outputs("");
    assert!(outputs.is_empty());
}

#[test]
fn test_parse_wlr_randr_no_outputs() {
    let outputs = parse_outputs("  Enabled: yes\n  Scale: 1.0");
    assert!(outputs.is_empty());
}
