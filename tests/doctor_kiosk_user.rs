//! `kioskctl doctor` keeps a passing `kiosk-user` check against the Kiosk
//! Account `kiosk` (#31). The check ID stays `kiosk-user`.
use serde_json::Value;
use std::path::Path;
use std::process::Command;

fn kiosk_user_check(config: &Path) -> Value {
    let out = Command::new(env!("CARGO_BIN_EXE_kioskctl"))
        .arg("--config")
        .arg(config)
        .arg("doctor")
        .env_remove("KIOSKCTL_CONFIG")
        .output()
        .expect("run kioskctl doctor");
    assert!(
        out.status.success(),
        "kioskctl doctor failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let report: Value = serde_json::from_slice(&out.stdout).expect("doctor prints JSON");
    report["checks"]
        .as_array()
        .expect("doctor lists checks")
        .iter()
        .find(|c| c["id"] == "kiosk-user")
        .cloned()
        .expect("doctor has a kiosk-user check")
}

fn assert_passes_for_kiosk(check: &Value) {
    assert_eq!(check["ok"], Value::Bool(true), "kiosk-user check: {check}");
    assert_eq!(
        check["message"], "dedicated user kiosk",
        "kiosk-user check: {check}"
    );
}

#[test]
fn doctor_kiosk_user_check_passes_with_built_in_defaults() {
    let dir = tempfile::tempdir().unwrap();
    // An absent config file means the built-in defaults.
    assert_passes_for_kiosk(&kiosk_user_check(&dir.path().join("absent.yaml")));
}

#[test]
fn doctor_kiosk_user_check_passes_with_shipped_example_config() {
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("config.yaml");
    std::fs::copy(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/config.yaml"),
        &config,
    )
    .unwrap();
    assert_passes_for_kiosk(&kiosk_user_check(&config));
}

#[test]
fn doctor_kiosk_user_check_falls_back_to_kiosk_when_unset() {
    // An unset (null) `system.kiosk_user` survives config migration, so the
    // doctor's own fallback is used; it must be the Kiosk Account, not the
    // Legacy Account.
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("config.yaml");
    std::fs::write(&config, "version: 12\nsystem:\n  kiosk_user: null\n").unwrap();
    assert_passes_for_kiosk(&kiosk_user_check(&config));
}
