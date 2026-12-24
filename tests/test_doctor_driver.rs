//! `kioskctl doctor` GPU Driver check (issue #41) and audio Driver check
//! (issue #42), tested at the doctor report with the three host probes
//! (render node, OS release, package query) pointed at fixtures in a temp dir,
//! and at the `kioskctl doctor` exit status with the same fixtures bound over
//! the real host paths in a bubblewrap sandbox.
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
    // Only the audio query runs; nothing asks about mesa.
    assert_eq!(host.pacman_calls(), vec![format!("-T {}", AUDIO.join(" "))]);
}

#[tokio::test]
async fn package_query_is_read_only() {
    for host in [
        Host::new().arch().render_node(),
        Host::new().arch().render_node().installed(&["mesa"]),
    ] {
        host.report().await;
        let mut calls = host.pacman_calls();
        calls.sort();
        assert_eq!(
            calls,
            vec!["-T mesa".to_owned(), format!("-T {}", AUDIO.join(" "))]
        );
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
async fn existing_checks_are_unchanged_and_the_driver_checks_come_last() {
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
            "gpu-driver",
            "audio-driver"
        ]
    );
    let kiosk_user = check(&report, "kiosk-user");
    assert_eq!(kiosk_user["ok"], true);
    assert_eq!(kiosk_user["message"], "dedicated user kiosk");
}

#[test]
fn doctor_command_exits_zero_with_the_driver_checks() {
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
    check(&report, "audio-driver");
    let not_ok = report["checks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["ok"] != true)
        .count() as u64;
    assert_eq!(warnings(&report), not_ok, "{gpu:#}");
}

// ---- audio Driver (issue #42) ----

/// The Arch audio stack, in the order the fix command names it.
const AUDIO: &[&str] = &[
    "pipewire",
    "pipewire-audio",
    "pipewire-alsa",
    "pipewire-pulse",
    "wireplumber",
    "alsa-card-profiles",
    "alsa-utils",
    "rtkit",
];
const AUDIO_GENERIC: &str = "install a PipeWire provider";

fn audio_fix(pkgs: &[&str]) -> String {
    format!("sudo pacman -S --needed {}", pkgs.join(" "))
}

fn not_ok_ids(report: &Value) -> Vec<&str> {
    report["checks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["ok"] != true)
        .map(|c| c["id"].as_str().unwrap())
        .collect()
}

#[tokio::test]
async fn arch_with_no_audio_packages_warns_with_pacman_fix() {
    let host = Host::new().arch().render_node().installed(&["mesa"]);
    let report = host.report().await;
    let audio = check(&report, "audio-driver");
    assert_eq!(audio["ok"], false, "{audio:#}");
    assert_eq!(audio["fix"], audio_fix(AUDIO), "{audio:#}");
    assert!(
        message(audio).contains(&format!("Fix: {}", audio_fix(AUDIO))),
        "fix command missing: {audio:#}"
    );
}

#[tokio::test]
async fn audio_present_passes_without_a_warning() {
    let host = Host::new().arch().render_node().installed(AUDIO);
    let report = host.report().await;
    let audio = check(&report, "audio-driver");
    assert_eq!(audio["ok"], true, "{audio:#}");
    assert!(!message(audio).contains("pacman"), "{audio:#}");
    assert!(audio["fix"].is_null(), "{audio:#}");
}

#[tokio::test]
async fn partial_audio_stack_fix_names_only_the_missing_packages() {
    let host =
        Host::new()
            .arch()
            .installed(&["pipewire", "pipewire-audio", "wireplumber", "alsa-utils"]);
    let report = host.report().await;
    let audio = check(&report, "audio-driver");
    let missing = [
        "pipewire-alsa",
        "pipewire-pulse",
        "alsa-card-profiles",
        "rtkit",
    ];
    assert_eq!(audio["ok"], false, "{audio:#}");
    assert_eq!(audio["fix"], audio_fix(&missing), "{audio:#}");
}

#[tokio::test]
async fn non_arch_distro_gets_the_generic_pipewire_message() {
    for os in [
        "NAME=\"Ubuntu\"\nID=ubuntu\nID_LIKE=debian\n",
        "ID_LIKE=arch\nID=endeavouros\n",
    ] {
        let host = Host::new().os_release(os).render_node();
        let report = host.report().await;
        let audio = check(&report, "audio-driver");
        assert_eq!(audio["ok"], false, "{audio:#}");
        assert!(message(audio).contains(AUDIO_GENERIC), "{audio:#}");
        assert!(!message(audio).contains("pacman"), "{audio:#}");
        assert!(audio["fix"].is_null(), "{audio:#}");
        assert!(host.pacman_calls().is_empty(), "{:?}", host.pacman_calls());
    }
}

#[tokio::test]
async fn unreadable_os_release_gets_the_generic_pipewire_message() {
    let host = Host::new().render_node(); // no os-release file at all
    let report = host.report().await;
    let audio = check(&report, "audio-driver");
    assert_eq!(audio["ok"], false, "{audio:#}");
    assert!(message(audio).contains(AUDIO_GENERIC), "{audio:#}");
    assert!(audio["fix"].is_null(), "{audio:#}");
    // The GPU check keeps its own generic message.
    let gpu = check(&report, "gpu-driver");
    assert!(message(gpu).contains(GENERIC), "{gpu:#}");
    assert!(!message(gpu).contains(AUDIO_GENERIC), "{gpu:#}");
}

#[tokio::test]
async fn failing_package_query_is_not_read_as_audio_installed() {
    let host = Host::new().arch().installed(AUDIO);
    fs::write(
        host.dir.path().join("query-error"),
        "error: could not open database\n",
    )
    .unwrap();
    let report = host.report().await;
    let audio = check(&report, "audio-driver");
    assert_eq!(audio["ok"], false, "{audio:#}");
    assert!(message(audio).contains(AUDIO_GENERIC), "{audio:#}");
    assert!(
        message(audio).contains("could not open database"),
        "{audio:#}"
    );
    assert!(audio["fix"].is_null(), "{audio:#}");
}

#[tokio::test]
async fn audio_check_does_not_need_a_render_node() {
    let present = Host::new().arch().installed(AUDIO);
    assert_eq!(check(&present.report().await, "audio-driver")["ok"], true);
    let missing = Host::new().arch();
    assert_eq!(
        check(&missing.report().await, "audio-driver")["fix"],
        audio_fix(AUDIO)
    );
}

#[tokio::test]
async fn hanging_queries_time_out_together() {
    let host = Host::new().arch().render_node();
    fs::write(host.dir.path().join("query-hangs"), "").unwrap();
    let started = std::time::Instant::now();
    let report = host.report().await;
    // Both queries hang; they run side by side, so one 5 s limit, not two.
    assert!(started.elapsed() < std::time::Duration::from_secs(9));
    for id in ["gpu-driver", "audio-driver"] {
        let c = check(&report, id);
        assert_eq!(c["ok"], false, "{c:#}");
        assert!(message(c).contains("did not answer"), "{c:#}");
    }
}

fn all_drivers() -> Vec<&'static str> {
    let mut v = vec!["mesa"];
    v.extend_from_slice(AUDIO);
    v
}

#[tokio::test]
async fn only_the_missing_driver_is_reported_and_each_adds_one_warning() {
    let both_present = Host::new().arch().render_node().installed(&all_drivers());
    let gpu_missing = Host::new().arch().render_node().installed(AUDIO);
    let audio_missing = Host::new().arch().render_node().installed(&["mesa"]);
    let both_missing = Host::new().arch().render_node();
    let base = both_present.report().await;
    let gpu_only = gpu_missing.report().await;
    let audio_only = audio_missing.report().await;
    let both = both_missing.report().await;

    let others: Vec<&str> = not_ok_ids(&base);
    assert!(!others.contains(&"gpu-driver") && !others.contains(&"audio-driver"));
    let with = |extra: &[&'static str]| {
        let mut v = others.clone();
        v.extend_from_slice(extra);
        v
    };
    assert_eq!(not_ok_ids(&gpu_only), with(&["gpu-driver"]));
    assert_eq!(check(&gpu_only, "audio-driver")["ok"], true);
    assert_eq!(not_ok_ids(&audio_only), with(&["audio-driver"]));
    assert_eq!(check(&audio_only, "gpu-driver")["ok"], true);
    assert_eq!(not_ok_ids(&both), with(&["gpu-driver", "audio-driver"]));

    assert_eq!(warnings(&gpu_only), warnings(&base) + 1);
    assert_eq!(warnings(&audio_only), warnings(&base) + 1);
    assert_eq!(warnings(&both), warnings(&base) + 2);
    for r in [&base, &gpu_only, &audio_only, &both] {
        assert_eq!(warnings(r), not_ok_ids(r).len() as u64, "{r:#}");
    }
}

// ---- `kioskctl doctor` exit status, end to end ----

/// Runs the built `kioskctl doctor` in a bubblewrap sandbox (the installer
/// harness needs bubblewrap too) with the fixture render node directory over
/// `/dev/dri`, the fixture OS release over `/etc/os-release` and the pacman
/// stub first on `PATH`, so the real default probes read the fixtures.
fn doctor_in_sandbox(host: &Host) -> (std::process::ExitStatus, Value) {
    let p = host.dir.path();
    let os = p.join("os-release");
    if !os.exists() {
        // "Unreadable" whatever the privileges (CI may run as root, where a
        // mode-000 file is still readable): not valid UTF-8, so reading it
        // fails. It says Arch, so a read that succeeds fails the test.
        fs::write(&os, b"ID=arch\n\xff\n").unwrap();
    }
    // /etc/os-release is usually a symlink (to ../usr/lib/os-release), and
    // older bubblewrap refuses a symlink as a mount destination: bind over
    // the file it resolves to.
    let os_release_mount =
        fs::canonicalize("/etc/os-release").unwrap_or_else(|_| "/etc/os-release".into());
    let out = std::process::Command::new("bwrap")
        .args(["--unshare-all", "--die-with-parent", "--ro-bind", "/", "/"])
        .args(["--dev", "/dev", "--proc", "/proc"])
        .arg("--bind")
        .arg(p)
        .arg(p)
        .arg("--ro-bind")
        .arg(p.join("dri"))
        .arg("/dev/dri")
        .arg("--ro-bind")
        .arg(&os)
        .arg(&os_release_mount)
        .arg("--setenv")
        .arg("PATH")
        .arg(format!("{}:/usr/bin:/bin", p.join("bin").display()))
        .arg(env!("CARGO_BIN_EXE_kioskctl"))
        .arg("--config")
        .arg(p.join("absent.yaml"))
        .arg("doctor")
        .output()
        .expect(
            "run bwrap (bubblewrap is needed for this test, as for tests/test_install_harness.sh)",
        );
    let report = serde_json::from_slice(&out.stdout)
        .unwrap_or_else(|e| panic!("doctor prints JSON ({e}): {out:?}"));
    (out.status, report)
}

#[test]
fn doctor_exits_zero_in_every_driver_case() {
    let cases: Vec<(&str, Host, &[&str])> = vec![
        (
            "both present",
            Host::new().arch().render_node().installed(&all_drivers()),
            &[],
        ),
        (
            "gpu missing",
            Host::new().arch().render_node().installed(AUDIO),
            &["gpu-driver"],
        ),
        (
            "audio missing",
            Host::new().arch().render_node().installed(&["mesa"]),
            &["audio-driver"],
        ),
        (
            "both missing",
            Host::new().arch().render_node(),
            &["gpu-driver", "audio-driver"],
        ),
        (
            "no render node",
            Host::new().arch().installed(AUDIO),
            &["gpu-driver"],
        ),
        (
            "non-arch",
            Host::new().os_release("ID=ubuntu\n").render_node(),
            &["gpu-driver", "audio-driver"],
        ),
        (
            "unreadable os-release",
            Host::new().render_node(),
            &["gpu-driver", "audio-driver"],
        ),
    ];
    let mut base_warnings = None;
    for (name, host, missing) in &cases {
        let (status, report) = doctor_in_sandbox(host);
        assert!(status.success(), "{name}: {status:?}");
        let ids = not_ok_ids(&report);
        for id in ["gpu-driver", "audio-driver"] {
            assert_eq!(
                ids.contains(&id),
                missing.contains(&id),
                "{name}: {report:#}"
            );
        }
        assert_eq!(warnings(&report), ids.len() as u64, "{name}");
        let base = *base_warnings.get_or_insert(warnings(&report));
        assert_eq!(warnings(&report), base + missing.len() as u64, "{name}");
        if *name == "both missing" {
            assert_eq!(check(&report, "audio-driver")["fix"], audio_fix(AUDIO));
            assert_eq!(
                check(&report, "gpu-driver")["fix"],
                "sudo pacman -S --needed mesa"
            );
        }
        if *name == "non-arch" || *name == "unreadable os-release" {
            assert!(
                message(check(&report, "audio-driver")).contains(AUDIO_GENERIC),
                "{name}"
            );
        }
        // Only the read-only deptest ever reaches pacman.
        for call in host.pacman_calls() {
            assert!(call.starts_with("-T "), "{name}: pacman {call}");
        }
    }
}
