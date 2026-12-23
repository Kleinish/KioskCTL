//! The default `system.session_service` is `kioskctl-browser.service`, the
//! unit that runs the Browser (#50). An explicit value is kept in the
//! effective config, loading never rewrites the config file, and
//! `system.tty` keeps its meaning and its `tty1` default.
use serde_json::Value;
use std::path::Path;
use std::process::Command;

const BROWSER_UNIT: &str = "kioskctl-browser.service";

/// The merged config as `kioskctl print-config` reports it.
fn effective_system(config: &Path) -> Value {
    let out = Command::new(env!("CARGO_BIN_EXE_kioskctl"))
        .arg("--config")
        .arg(config)
        .arg("print-config")
        .env_remove("KIOSKCTL_CONFIG")
        .output()
        .expect("run kioskctl print-config");
    assert!(
        out.status.success(),
        "kioskctl print-config failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    let cfg: Value = serde_yaml::from_slice(&out.stdout).expect("print-config prints YAML");
    cfg["system"].clone()
}

fn write_config(dir: &Path, yaml: &str) -> std::path::PathBuf {
    let path = dir.join("config.yaml");
    std::fs::write(&path, yaml).unwrap();
    path
}

#[test]
fn built_in_defaults_select_the_browser_unit() {
    let dir = tempfile::tempdir().unwrap();
    // An absent config file means the built-in defaults.
    let system = effective_system(&dir.path().join("absent.yaml"));
    assert_eq!(system["session_service"], BROWSER_UNIT);
    assert_eq!(system["tty"], "tty1");
}

#[test]
fn omitted_session_service_selects_the_browser_unit() {
    let dir = tempfile::tempdir().unwrap();
    let config = write_config(
        dir.path(),
        "version: 12\nsystem:\n  kiosk_user: kiosk\n  tty: tty1\n",
    );
    let system = effective_system(&config);
    assert_eq!(system["session_service"], BROWSER_UNIT);
}

#[test]
fn config_without_a_system_section_selects_the_browser_unit() {
    let dir = tempfile::tempdir().unwrap();
    let config = write_config(dir.path(), "device:\n  name: lobby\n");
    let system = effective_system(&config);
    assert_eq!(system["session_service"], BROWSER_UNIT);
    assert_eq!(system["tty"], "tty1");
}

#[test]
fn shipped_example_config_names_the_browser_unit() {
    let example = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/config.yaml");
    let raw: Value = serde_yaml::from_str(&std::fs::read_to_string(&example).unwrap()).unwrap();
    assert_eq!(raw["system"]["session_service"], BROWSER_UNIT);
    assert_eq!(raw["system"]["tty"], "tty1");
    // Load a copy so the shipped file can never be touched by the binary.
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("config.yaml");
    std::fs::copy(&example, &config).unwrap();
    assert_eq!(effective_system(&config)["session_service"], BROWSER_UNIT);
}

#[test]
fn explicit_session_service_is_preserved_in_effective_config_and_not_rewritten() {
    let dir = tempfile::tempdir().unwrap();
    for explicit in ["getty@tty1.service", "my-kiosk.service"] {
        let yaml = format!("version: 12\nsystem:\n  session_service: {explicit}\n  tty: tty1\n");
        let config = write_config(dir.path(), &yaml);
        let system = effective_system(&config);
        assert_eq!(system["session_service"], explicit);
        assert_eq!(
            std::fs::read_to_string(&config).unwrap(),
            yaml,
            "loading must not rewrite an existing config"
        );
    }
}

#[test]
fn explicit_tty_is_honored_independently_of_session_service() {
    let dir = tempfile::tempdir().unwrap();
    let config = write_config(dir.path(), "system:\n  tty: tty7\n");
    let system = effective_system(&config);
    assert_eq!(system["tty"], "tty7");
    assert_eq!(system["session_service"], BROWSER_UNIT);
}
