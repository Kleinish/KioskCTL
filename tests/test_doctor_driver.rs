//! `kioskctl doctor` GPU Driver check (issue #41), tested at the doctor
//! report with the three host probes (render node, OS release, package query)
//! pointed at fixtures in a temp dir.
use kioskctl::{config, doctor};
use serde_json::Value;
use std::{fs, path::Path};

/// Fixtures for the probes: `dri/` for render nodes, an `os-release` file
/// and `bin/pacman`, a link to the recording stub in `tests/doctor-fixtures`,
/// which reports only the packages listed in `installed`.
struct Host {
    dir: tempfile::TempDir,
}

impl Host {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        fs::create_dir(dir.path().join("dri")).unwrap();
        fs::create_dir(dir.path().join("bin")).unwrap();
        fs::write(dir.path().join("installed"), "").unwrap();
        let stub = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/doctor-fixtures/pacman");
        std::os::unix::fs::symlink(stub, dir.path().join("bin/pacman")).unwrap();
        Host { dir }
    }
    fn arch(self) -> Self {
        self.os_release("NAME=\"Arch Linux\"\nID=arch\nBUILD_ID=rolling\n")
    }
    fn os_release(self, text: &str) -> Self {
        fs::write(self.dir.path().join("os-release"), text).unwrap();
        self
    }
    fn render_node(self) -> Self {
        fs::write(self.dir.path().join("dri/renderD128"), "").unwrap();
        self
    }
    fn installed(self, pkgs: &[&str]) -> Self {
        fs::write(self.dir.path().join("installed"), pkgs.join("\n") + "\n").unwrap();
        self
    }
    fn probes(&self) -> doctor::HostProbes {
        let p = self.dir.path();
        doctor::HostProbes {
            render_dir: p.join("dri"),
            os_release: p.join("os-release"),
            query_dir: Some(p.join("bin")),
        }
    }
    fn pacman_calls(&self) -> Vec<String> {
        fs::read_to_string(self.dir.path().join("pacman.log"))
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }
    async fn report(&self) -> Value {
        doctor::diagnostics(&config::default_config(), &self.probes()).await
    }
}

fn check<'a>(report: &'a Value, id: &str) -> &'a Value {
    report["checks"]
        .as_array()
        .expect("checks array")
        .iter()
        .find(|c| c["id"] == id)
        .unwrap_or_else(|| panic!("no {id} check in {report:#}"))
}

fn message(c: &Value) -> &str {
    c["message"].as_str().expect("message string")
}

#[tokio::test]
async fn arch_with_render_node_and_no_mesa_warns_with_pacman_fix() {
    let host = Host::new().arch().render_node();
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(
        message(gpu).contains("pacman -S --needed mesa"),
        "fix command missing: {gpu:#}"
    );
    assert_eq!(gpu["fix"], "sudo pacman -S --needed mesa", "{gpu:#}");
}

fn warnings(report: &Value) -> u64 {
    report["summary"]["warnings"]
        .as_u64()
        .expect("summary.warnings")
}

const GENERIC: &str = "install a Mesa provider";

#[tokio::test]
async fn mesa_present_passes_without_a_warning() {
    let host = Host::new().arch().render_node().installed(&["mesa"]);
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], true, "{gpu:#}");
    assert!(!message(gpu).contains("pacman"), "{gpu:#}");
    assert!(gpu["fix"].is_null(), "{gpu:#}");
}

#[tokio::test]
async fn missing_gpu_driver_adds_exactly_one_warning() {
    let present = Host::new().arch().render_node().installed(&["mesa"]);
    let missing = Host::new().arch().render_node();
    let (with_driver, without_driver) = (present.report().await, missing.report().await);
    assert_eq!(warnings(&without_driver), warnings(&with_driver) + 1);
    let not_ok = without_driver["checks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["ok"] != true)
        .count() as u64;
    assert_eq!(warnings(&without_driver), not_ok);
}

#[tokio::test]
async fn non_arch_distro_gets_the_generic_mesa_message() {
    let host = Host::new()
        .os_release("NAME=\"Ubuntu\"\nID=ubuntu\nID_LIKE=debian\n")
        .render_node();
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
    assert!(!message(gpu).contains("pacman"), "{gpu:#}");
    assert!(gpu["fix"].is_null(), "{gpu:#}");
}

#[tokio::test]
async fn arch_derivative_matches_the_installer_rule_and_gets_the_generic_message() {
    // The installer accepts only ID=arch; ID_LIKE=arch is another distro.
    let host = Host::new()
        .os_release("ID_LIKE=arch\nID=endeavouros\n")
        .render_node();
    let report = host.report().await;
    assert!(message(check(&report, "gpu-driver")).contains(GENERIC));
}

#[tokio::test]
async fn quoted_arch_id_is_recognised() {
    let host = Host::new()
        .os_release("VERSION_ID=1\nID=\"arch\"\n")
        .render_node();
    let report = host.report().await;
    assert_eq!(
        check(&report, "gpu-driver")["fix"],
        "sudo pacman -S --needed mesa"
    );
}

#[tokio::test]
async fn arch_linux_arm_uses_the_arch_entry() {
    // The installer's `^ID=arch` check accepts Arch Linux ARM too.
    let host = Host::new()
        .os_release("ID=archarm\nID_LIKE=arch\n")
        .render_node();
    let report = host.report().await;
    assert_eq!(
        check(&report, "gpu-driver")["fix"],
        "sudo pacman -S --needed mesa"
    );
}

#[tokio::test]
async fn unreadable_os_release_gets_the_generic_mesa_message() {
    let host = Host::new().render_node(); // no os-release file at all
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
    assert!(gpu["fix"].is_null(), "{gpu:#}");
}

#[tokio::test]
async fn arch_without_a_working_package_query_gets_the_generic_message() {
    let host = Host::new().arch().render_node();
    fs::remove_file(host.dir.path().join("bin/pacman")).unwrap();
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
    assert!(gpu["fix"].is_null(), "{gpu:#}");
}

#[tokio::test]
async fn failing_package_query_is_not_read_as_installed() {
    let host = Host::new().arch().render_node().installed(&["mesa"]);
    fs::write(
        host.dir.path().join("query-error"),
        "error: could not open database\n",
    )
    .unwrap();
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
    assert!(message(gpu).contains("could not open database"), "{gpu:#}");
}

#[tokio::test]
async fn hanging_package_query_times_out_as_not_checked() {
    let host = Host::new().arch().render_node().installed(&["mesa"]);
    fs::write(host.dir.path().join("query-hangs"), "").unwrap();
    let started = std::time::Instant::now();
    let report = host.report().await;
    assert!(started.elapsed() < std::time::Duration::from_secs(30));
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains("did not answer"), "{gpu:#}");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
}

#[tokio::test]
async fn no_render_node_says_so_and_blames_no_package() {
    let host = Host::new().arch(); // mesa missing too, but there is no GPU
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains("render node"), "{gpu:#}");
    for blamed in ["mesa", "Mesa", "pacman", "install"] {
        assert!(!message(gpu).contains(blamed), "names {blamed}: {gpu:#}");
    }
    assert!(gpu["fix"].is_null(), "{gpu:#}");
    assert!(host.pacman_calls().is_empty(), "{:?}", host.pacman_calls());
}

#[tokio::test]
async fn package_query_is_read_only() {
    for host in [
        Host::new().arch().render_node(),
        Host::new().arch().render_node().installed(&["mesa"]),
    ] {
        host.report().await;
        assert_eq!(host.pacman_calls(), vec!["-T mesa"]);
    }
    let other = Host::new().os_release("ID=fedora\n").render_node();
    other.report().await;
    assert!(
        other.pacman_calls().is_empty(),
        "{:?}",
        other.pacman_calls()
    );
}

#[tokio::test]
async fn existing_checks_are_unchanged_and_gpu_driver_comes_last() {
    let host = Host::new().arch().render_node();
    let report = host.report().await;
    let ids: Vec<&str> = report["checks"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["id"].as_str().unwrap())
        .collect();
    assert_eq!(
        ids,
        [
            "kiosk-user",
            "runtime-dir",
            "browser-executable",
            "devtools",
            "wayland-output",
            "audio",
            "gpu-driver"
        ]
    );
    let kiosk_user = check(&report, "kiosk-user");
    assert_eq!(kiosk_user["ok"], true);
    assert_eq!(kiosk_user["message"], "dedicated user kiosk");
}

#[test]
fn doctor_command_exits_zero_with_the_gpu_driver_check() {
    let tmp = tempfile::tempdir().unwrap();
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_kioskctl"))
        .arg("--config")
        .arg(tmp.path().join("absent.yaml")) // defaults
        .arg("doctor")
        .output()
        .expect("run kioskctl doctor");
    assert!(out.status.success(), "{out:?}");
    let report: Value = serde_json::from_slice(&out.stdout).expect("doctor prints JSON");
    let gpu = check(&report, "gpu-driver");
    let not_ok = report["checks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["ok"] != true)
        .count() as u64;
    assert_eq!(warnings(&report), not_ok, "{gpu:#}");
}
