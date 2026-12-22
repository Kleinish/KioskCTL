//! `kioskctl doctor`: the diagnostics report and its checks.
use crate::{browser, hardware};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// The host probes the Driver checks read. Every field points at a real host
/// location by default and can be pointed at fixtures in tests.
#[derive(Debug, Clone)]
pub struct HostProbes {
    /// Directory holding DRM render nodes (`renderD*`).
    pub render_dir: PathBuf,
    /// The OS release file (`ID=` names the distro).
    pub os_release: PathBuf,
    /// The pacman executable, used only for the read-only `pacman -Q` query.
    pub pacman: PathBuf,
}

impl Default for HostProbes {
    fn default() -> Self {
        HostProbes {
            render_dir: "/dev/dri".into(),
            os_release: "/etc/os-release".into(),
            pacman: "pacman".into(),
        }
    }
}

/// The GPU and audio packages for one distro, and how to install them.
/// Adding a distro is one entry in [`DISTROS`]; the check logic does not change.
#[derive(Debug)]
pub struct DistroDrivers {
    /// The `ID=` value from the OS release.
    pub id: &'static str,
    /// Packages that make up the GPU Driver.
    pub gpu: &'static [&'static str],
    /// The install command; the missing packages are appended.
    pub install: &'static str,
}

/// Driver packages by distro. Only Arch is filled in (ADR 0001).
pub const DISTROS: &[DistroDrivers] = &[DistroDrivers {
    id: "arch",
    gpu: &["mesa"],
    install: "sudo pacman -S --needed",
}];

/// What the package query found for a distro's Driver packages.
#[derive(Debug, PartialEq, Eq)]
pub enum Packages {
    Installed,
    Missing(Vec<&'static str>),
    /// The query could not run (no pacman, unexpected error).
    Unknown(String),
}

/// The ID of the distro in an OS release file, if it can be read.
fn distro_id(os_release: &str) -> Option<&str> {
    os_release.lines().find_map(|line| {
        line.strip_prefix("ID=")
            .map(|v| v.trim().trim_matches('"').trim_matches('\''))
            .filter(|v| !v.is_empty())
    })
}

fn has_render_node(dir: &Path) -> bool {
    std::fs::read_dir(dir)
        .map(|entries| {
            entries
                .flatten()
                .any(|e| e.file_name().to_string_lossy().starts_with("renderD"))
        })
        .unwrap_or(false)
}

/// Read-only package query: `pacman -Q <pkgs>`. pacman prints
/// `error: package 'x' was not found` on stderr for each missing package.
async fn query_packages(pacman: &Path, pkgs: &'static [&'static str]) -> Packages {
    let out = match tokio::process::Command::new(pacman)
        .arg("-Q")
        .args(pkgs)
        .stdin(std::process::Stdio::null())
        .output()
        .await
    {
        Ok(out) => out,
        Err(e) => return Packages::Unknown(format!("cannot run {}: {e}", pacman.display())),
    };
    let stderr = String::from_utf8_lossy(&out.stderr);
    let missing: Vec<&'static str> = pkgs
        .iter()
        .copied()
        .filter(|p| stderr.contains(&format!("package '{p}' was not found")))
        .collect();
    if out.status.success() && missing.is_empty() {
        Packages::Installed
    } else if !missing.is_empty() {
        Packages::Missing(missing)
    } else {
        Packages::Unknown(format!("pacman -Q failed: {}", stderr.trim()))
    }
}

/// The GPU Driver decision: a pure function over the probe results.
pub fn gpu_driver_decision(
    render_node: bool,
    distro: Option<&DistroDrivers>,
    packages: Option<&Packages>,
) -> Value {
    const ID: &str = "gpu-driver";
    const GENERIC: &str = "install a Mesa provider with your distribution's package manager";
    if !render_node {
        return json!({"id":ID,"ok":false,"message":"no GPU render node (/dev/dri/renderD*): the kernel exposes no GPU to this machine; check the hardware, the kernel driver and firmware","fix":Value::Null});
    }
    let (Some(distro), Some(packages)) = (distro, packages) else {
        return json!({"id":ID,"ok":false,"message":format!("GPU Driver not checked on this distribution: {GENERIC}"),"fix":Value::Null});
    };
    match packages {
        Packages::Installed => {
            json!({"id":ID,"ok":true,"message":format!("GPU Driver installed: {}", distro.gpu.join(" "))})
        }
        Packages::Missing(missing) => {
            let fix = format!("{} {}", distro.install, missing.join(" "));
            json!({"id":ID,"ok":false,"message":format!("GPU Driver missing: {} not installed. Fix: {fix}", missing.join(" ")),"fix":fix})
        }
        Packages::Unknown(why) => {
            json!({"id":ID,"ok":false,"message":format!("GPU Driver not checked ({why}): {GENERIC}"),"fix":Value::Null})
        }
    }
}

/// Probe the host and decide the GPU Driver check. Never installs anything.
pub async fn gpu_driver_check(probes: &HostProbes) -> Value {
    let render_node = has_render_node(&probes.render_dir);
    let os_release = std::fs::read_to_string(&probes.os_release).ok();
    let distro = os_release
        .as_deref()
        .and_then(distro_id)
        .and_then(|id| DISTROS.iter().find(|d| d.id == id));
    let packages = match (render_node, distro) {
        (true, Some(d)) => Some(query_packages(&probes.pacman, d.gpu).await),
        _ => None,
    };
    gpu_driver_decision(render_node, distro, packages.as_ref())
}

pub async fn diagnostics(c: &Value, probes: &HostProbes) -> Value {
    let audio = hardware::audio(c).await;
    let display = hardware::display_diagnostics(c).await;
    let browser_ready = browser::available(c).await;
    let runtime = display
        .get("runtime_dir")
        .and_then(Value::as_str)
        .unwrap_or("");
    let outputs = display
        .get("outputs")
        .and_then(Value::as_array)
        .map(|v| !v.is_empty())
        .unwrap_or(false);
    let checks = vec![
        json!({"id":"kiosk-user","ok":true,"message":format!("dedicated user {}",c.pointer("/system/kiosk_user").and_then(Value::as_str).unwrap_or("kiosk"))}),
        json!({"id":"runtime-dir","ok":Path::new(runtime).exists(),"message":runtime}),
        json!({"id":"browser-executable","ok":browser::executable(c).is_some(),"message":browser::executable(c).unwrap_or_else(||"unavailable".into())}),
        json!({"id":"devtools","ok":browser_ready,"message":format!("127.0.0.1:{}",c.pointer("/browser/devtools_port").and_then(Value::as_u64).unwrap_or(9222))}),
        json!({"id":"wayland-output","ok":outputs,"message":display.get("error").and_then(Value::as_str).unwrap_or("output detected")}),
        json!({"id":"audio","ok":audio["available"],"message":audio["provider"].as_str().unwrap_or("no provider")}),
        gpu_driver_check(probes).await,
    ];
    let ok = checks
        .iter()
        .filter(|x| x.get("ok").and_then(Value::as_bool) == Some(true))
        .count();
    json!({"checks":checks,"summary":{"ok":ok,"warnings":checks.len()-ok},"browser":{"provider":c.pointer("/browser/provider").cloned().unwrap_or(json!("auto")),"version":Value::Null},"audio":audio,"display":display,"input_devices":[],"touch_mapping":{"enabled":false},"mqtt":{"enabled":c.pointer("/mqtt/enabled").and_then(Value::as_bool).unwrap_or(false),"connected":false,"host":c.pointer("/mqtt/host"),"port":c.pointer("/mqtt/port")},"plugins":{"homeassistant":c.pointer("/plugins/homeassistant").cloned().unwrap_or(json!({}))}})
}
