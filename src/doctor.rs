//! `kioskctl doctor`: the diagnostics report and its checks.
use crate::{browser, hardware};
use serde_json::{Value, json};
use std::{
    path::{Path, PathBuf},
    time::Duration,
};

/// The host probes the Driver checks read. Every field points at the real
/// location by default and can be pointed at fixtures in tests.
#[derive(Debug, Clone)]
pub struct HostProbes {
    /// Directory holding DRM render nodes (`renderD*`).
    pub render_dir: PathBuf,
    /// The OS release file (`ID=` names the distro).
    pub os_release: PathBuf,
    /// Where the distro's package query program is found; `None` uses `PATH`.
    pub query_dir: Option<PathBuf>,
}

impl Default for HostProbes {
    fn default() -> Self {
        HostProbes {
            render_dir: "/dev/dri".into(),
            os_release: "/etc/os-release".into(),
            query_dir: None,
        }
    }
}

/// The GPU Driver packages for one distro, how to query them and how to
/// install them. Adding a distro is one entry in [`DISTROS`].
struct DistroDrivers {
    /// `ID=` values from the OS release that use this entry.
    ids: &'static [&'static str],
    /// Packages that make up the GPU Driver.
    gpu: &'static [&'static str],
    /// Read-only query: given the packages, exits 0 when all are installed,
    /// or `query_missing_status` and prints the missing ones, one per line.
    query: &'static [&'static str],
    query_missing_status: i32,
    /// The install command; the missing packages are appended.
    install: &'static str,
}

/// Driver packages by distro. Only Arch is filled in (ADR 0001); like the
/// installer's `^ID=arch` check it covers Arch Linux ARM (`ID=archarm`).
/// `pacman -T` (deptest) also accepts providers such as `mesa-git`.
const DISTROS: &[DistroDrivers] = &[DistroDrivers {
    ids: &["arch", "archarm"],
    gpu: &["mesa"],
    query: &["pacman", "-T"],
    query_missing_status: 127,
    install: "sudo pacman -S --needed",
}];

const QUERY_TIMEOUT: Duration = Duration::from_secs(5);

/// What the package query found for a distro's Driver packages.
enum PackageQuery {
    Installed,
    Missing(Vec<&'static str>),
    /// The query could not run or gave an unexpected answer.
    Unknown(String),
}

/// The ID of the distro in an OS release file, if there is one.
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

async fn query_packages(distro: &DistroDrivers, query_dir: Option<&Path>) -> PackageQuery {
    let (name, args) = distro.query.split_first().expect("query has a program");
    let program = query_dir.map_or_else(|| PathBuf::from(name), |d| d.join(name));
    let mut cmd = tokio::process::Command::new(&program);
    cmd.args(args)
        .args(distro.gpu)
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
    let out = match tokio::time::timeout(QUERY_TIMEOUT, cmd.output()).await {
        Ok(Ok(out)) => out,
        Ok(Err(e)) => return PackageQuery::Unknown(format!("cannot run {name}: {e}")),
        Err(_) => return PackageQuery::Unknown(format!("{name} did not answer")),
    };
    let stdout = String::from_utf8_lossy(&out.stdout);
    let missing: Vec<&'static str> = distro
        .gpu
        .iter()
        .copied()
        .filter(|p| stdout.lines().any(|l| l.trim() == *p))
        .collect();
    match out.status.code() {
        Some(0) => PackageQuery::Installed,
        Some(c) if c == distro.query_missing_status && !missing.is_empty() => {
            PackageQuery::Missing(missing)
        }
        _ => PackageQuery::Unknown(format!(
            "{} failed: {}",
            distro.query.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        )),
    }
}

/// The GPU Driver decision: a pure function over the probe results.
fn gpu_driver_decision(
    render_node: bool,
    distro: Option<&DistroDrivers>,
    packages: Option<&PackageQuery>,
) -> Value {
    const ID: &str = "gpu-driver";
    const GENERIC: &str = "install a Mesa provider with your distribution's package manager";
    let warn =
        |message: String, fix: Value| json!({"id":ID,"ok":false,"message":message,"fix":fix});
    if !render_node {
        return warn(
            "no GPU render node (/dev/dri/renderD*): the kernel exposes no GPU on this Kiosk; check the hardware, the kernel module and firmware".into(),
            Value::Null,
        );
    }
    let (Some(distro), Some(packages)) = (distro, packages) else {
        return warn(
            format!("GPU Driver not checked on this distribution: {GENERIC}"),
            Value::Null,
        );
    };
    match packages {
        PackageQuery::Installed => {
            json!({"id":ID,"ok":true,"message":format!("GPU Driver installed: {}", distro.gpu.join(" ")),"fix":Value::Null})
        }
        PackageQuery::Missing(missing) => {
            let fix = format!("{} {}", distro.install, missing.join(" "));
            warn(
                format!(
                    "GPU Driver missing: {} not installed. Fix: {fix}",
                    missing.join(" ")
                ),
                json!(fix),
            )
        }
        PackageQuery::Unknown(why) => warn(
            format!("GPU Driver not checked ({why}): {GENERIC}"),
            Value::Null,
        ),
    }
}

/// Probe the host and decide the GPU Driver check. Never installs anything.
async fn gpu_driver_check(probes: &HostProbes) -> Value {
    let render_node = has_render_node(&probes.render_dir);
    let os_release = std::fs::read_to_string(&probes.os_release).ok();
    let distro = os_release
        .as_deref()
        .and_then(distro_id)
        .and_then(|id| DISTROS.iter().find(|d| d.ids.contains(&id)));
    let packages = match (render_node, distro) {
        (true, Some(d)) => Some(query_packages(d, probes.query_dir.as_deref()).await),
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
