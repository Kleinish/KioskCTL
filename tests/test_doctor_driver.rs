//! `kioskctl doctor` GPU Driver check (issue #41), tested at the doctor
//! report with the three host probes (render node, OS release, package query)
//! pointed at fixtures in a temp dir.
use kioskctl::{config, doctor};
use serde_json::Value;
use std::{fs, os::unix::fs::PermissionsExt};

/// A fake host: `dri/` for render nodes, an `os-release` file and a
/// recording `pacman` that reports only the packages listed in `installed`.
struct Host {
    dir: tempfile::TempDir,
}

impl Host {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        fs::create_dir(dir.path().join("dri")).unwrap();
        fs::write(dir.path().join("installed"), "").unwrap();
        let pacman = dir.path().join("pacman");
        let script = format!(
            "#!/bin/sh\n\
             echo \"$*\" >> '{log}'\n\
             [ \"$1\" = -Q ] || exit 2\n\
             shift\n\
             rc=0\n\
             for p in \"$@\"; do\n\
               if grep -qx \"$p\" '{installed}'; then echo \"$p 1.0-1\";\n\
               else echo \"error: package '$p' was not found\" >&2; rc=1; fi\n\
             done\n\
             exit $rc\n",
            log = dir.path().join("pacman.log").display(),
            installed = dir.path().join("installed").display(),
        );
        fs::write(&pacman, script).unwrap();
        fs::set_permissions(&pacman, fs::Permissions::from_mode(0o755)).unwrap();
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
            pacman: p.join("pacman"),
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
    assert!(gpu.get("fix").is_none_or(Value::is_null), "{gpu:#}");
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
    fs::remove_file(host.dir.path().join("pacman")).unwrap();
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
    assert!(gpu["fix"].is_null(), "{gpu:#}");
}

#[tokio::test]
async fn failing_package_query_is_not_read_as_installed() {
    let host = Host::new().arch().render_node().installed(&["mesa"]);
    let pacman = host.dir.path().join("pacman");
    fs::write(
        &pacman,
        "#!/bin/sh\necho 'error: could not open database' >&2\nexit 1\n",
    )
    .unwrap();
    let report = host.report().await;
    let gpu = check(&report, "gpu-driver");
    assert_eq!(gpu["ok"], false, "{gpu:#}");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
    assert!(message(gpu).contains("could not open database"), "{gpu:#}");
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
        assert_eq!(host.pacman_calls(), vec!["-Q mesa"]);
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
fn a_new_distro_is_one_table_entry() {
    // A hypothetical entry, fed through the same decision as the Arch one.
    let debian = doctor::DistroDrivers {
        id: "debian",
        gpu: &["mesa-vulkan-drivers", "libgl1-mesa-dri"],
        install: "sudo apt-get install",
    };
    let gpu = doctor::gpu_driver_decision(
        true,
        Some(&debian),
        Some(&doctor::Packages::Missing(vec!["libgl1-mesa-dri"])),
    );
    assert_eq!(gpu["ok"], false);
    assert_eq!(gpu["fix"], "sudo apt-get install libgl1-mesa-dri");
    let arch: Vec<&str> = doctor::DISTROS.iter().map(|d| d.id).collect();
    assert_eq!(arch, ["arch"], "only Arch is filled in (ADR 0001)");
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
