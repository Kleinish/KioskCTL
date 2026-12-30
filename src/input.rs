//! Input Suppression and touch mapping at the compositor (ADR-0004, #14).
//!
//! Stock Cage (0.3.1 on Arch) has no input settings, IPC or config of its
//! own. What it does honour is libinput's udev properties, which libinput
//! reads when a device is added, before it opens it:
//!
//! - `LIBINPUT_IGNORE_DEVICE=1`: libinput never opens the device, so Cage, and
//!   every client in the session (Chromium or a Launcher App), never receives
//!   its events;
//! - `LIBINPUT_CALIBRATION_MATRIX`: the device's default calibration.
//!
//! The Agent writes one managed udev rule file for the `input` settings, makes
//! udev re-evaluate the input devices and restarts the Cage session so
//! libinput re-adds them. The status is read back from the Kiosk: the udev
//! database says what libinput will do with a device, and the running Cage
//! process's open file descriptors say whether it has the device now.
//!
//! What this cannot suppress: pointers and keyboards that a Wayland client
//! creates through Cage's virtual-pointer and virtual-keyboard protocols, and
//! a client that reads `/dev/input` itself. See [`NOT_ENFORCED`].

use anyhow::{Context, Result};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// The managed rule file, relative to the [`InputRoot`].
pub const RULES_FILE: &str = "etc/udev/rules.d/99-kioskctl-input.rules";

/// What stock Cage cannot be made to suppress; reported in the status so no
/// one reads `active` as covering these.
pub const NOT_ENFORCED: &[&str] = &[
    "virtual pointers and keyboards that a Wayland client (for example a Launcher App) creates through Cage's zwlr_virtual_pointer_manager_v1 and zwp_virtual_keyboard_manager_v1; Cage 0.3.1 always offers both",
    "a process that reads /dev/input itself: the Kiosk Account (kiosk) is in the input group",
];

/// The `input` settings (`input.<key>`), all booleans.
pub const KEYS: &[&str] = &[
    "rotate_touch_with_display",
    "ignore_touch_mouse_emulation",
    "disable_touchpad_in_kiosk",
];

const IGNORE: &str = "LIBINPUT_IGNORE_DEVICE";
const MATRIX: &str = "LIBINPUT_CALIBRATION_MATRIX";
const SECTION_TOUCH_POINTER: &str = "# kioskctl: input.ignore_touch_mouse_emulation";
const SECTION_TOUCHPAD: &str = "# kioskctl: input.disable_touchpad_in_kiosk";
const SECTION_TOUCH_MAPPING: &str = "# kioskctl: input.rotate_touch_with_display";

/// The filesystem root the Kiosk's input state is read from (`sys/class/input`,
/// `run/udev/data`, `proc`) and the rule file is written under. Tests point it
/// at a fixture tree; the Agent uses `/`.
#[derive(Clone, Debug)]
pub struct InputRoot {
    root: PathBuf,
}

impl Default for InputRoot {
    fn default() -> Self {
        InputRoot { root: "/".into() }
    }
}

impl InputRoot {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        InputRoot { root: root.into() }
    }
    fn at(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }
    /// The managed udev rule file.
    pub fn rules_path(&self) -> PathBuf {
        self.at(RULES_FILE)
    }
}

/// One evdev node as udev and libinput see it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Device {
    /// `event5`
    pub event: String,
    pub name: String,
    pub phys: String,
    /// `touchscreen`, `touchpad`, `tablet`, `mouse`, `keyboard` or `other`,
    /// from udev's `ID_INPUT_*` classification.
    pub kind: &'static str,
    /// The udev database properties, or `None` when udev has no entry for the
    /// node (then libinput does not use it either).
    pub props: Option<BTreeMap<String, String>>,
}

impl Device {
    pub fn devnode(&self) -> String {
        format!("/dev/input/{}", self.event)
    }
    fn prop(&self, key: &str) -> Option<&str> {
        self.props.as_ref()?.get(key).map(String::as_str)
    }
    /// libinput's own test (`udev_device_should_be_ignored`): set and not "0".
    pub fn ignored_by_libinput(&self) -> bool {
        self.prop(IGNORE).map(|v| v != "0").unwrap_or(false)
    }
    pub fn calibration_matrix(&self) -> Option<&str> {
        self.prop(MATRIX)
    }
}

fn read_trimmed(p: &Path) -> Option<String> {
    fs::read_to_string(p)
        .ok()
        .map(|s| s.trim_end_matches(['\n', '\0']).trim().to_owned())
}

fn classify(props: Option<&BTreeMap<String, String>>) -> &'static str {
    let is = |k: &str| props.and_then(|p| p.get(k)).map(|v| v == "1") == Some(true);
    if is("ID_INPUT_TOUCHSCREEN") {
        "touchscreen"
    } else if is("ID_INPUT_TOUCHPAD") {
        "touchpad"
    } else if is("ID_INPUT_TABLET") {
        "tablet"
    } else if is("ID_INPUT_MOUSE") || is("ID_INPUT_POINTINGSTICK") {
        "mouse"
    } else if is("ID_INPUT_KEYBOARD") {
        "keyboard"
    } else {
        "other"
    }
}

fn udev_props(root: &InputRoot, dev: &str) -> Option<BTreeMap<String, String>> {
    let text = fs::read_to_string(root.at("run/udev/data").join(format!("c{dev}"))).ok()?;
    Some(
        text.lines()
            .filter_map(|l| l.strip_prefix("E:"))
            .filter_map(|kv| kv.split_once('='))
            .map(|(k, v)| (k.to_owned(), v.to_owned()))
            .collect(),
    )
}

fn event_number(name: &str) -> u64 {
    name.trim_start_matches("event").parse().unwrap_or(u64::MAX)
}

/// The Kiosk's evdev nodes, from sysfs and the udev database, in event order.
pub fn devices(root: &InputRoot) -> Vec<Device> {
    let mut out: Vec<Device> = fs::read_dir(root.at("sys/class/input"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let event = e.file_name().to_string_lossy().into_owned();
            if !event.starts_with("event") {
                return None;
            }
            let dir = e.path();
            let dev = read_trimmed(&dir.join("dev"))?;
            let props = udev_props(root, &dev);
            Some(Device {
                kind: classify(props.as_ref()),
                name: read_trimmed(&dir.join("device/name")).unwrap_or_default(),
                phys: read_trimmed(&dir.join("device/phys")).unwrap_or_default(),
                event,
                props,
            })
        })
        .collect();
    out.sort_by_key(|d| event_number(&d.event));
    out
}

/// The running Cage compositor, as far as the Agent can see it.
#[derive(Clone, Debug, Default)]
pub struct Compositor {
    pub pids: Vec<u32>,
    /// Input nodes Cage has open; `None` when its descriptors can't be read.
    pub open: Option<BTreeSet<String>>,
    /// When the oldest Cage process started (seconds since the epoch).
    pub started: Option<u64>,
}

fn boot_time(root: &InputRoot) -> Option<u64> {
    fs::read_to_string(root.at("proc/stat"))
        .ok()?
        .lines()
        .find_map(|l| l.strip_prefix("btime ")?.trim().parse().ok())
}

fn clock_ticks() -> u64 {
    // SAFETY: sysconf has no preconditions.
    let t = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
    if t > 0 { t as u64 } else { 100 }
}

fn process_start(root: &InputRoot, pid: u32, btime: Option<u64>) -> Option<u64> {
    let stat = fs::read_to_string(root.at("proc").join(pid.to_string()).join("stat")).ok()?;
    // Field 22 (starttime); fields after the parenthesised comm.
    let after = stat.rsplit_once(')')?.1;
    let ticks: u64 = after.split_whitespace().nth(19)?.parse().ok()?;
    Some(btime? + ticks / clock_ticks())
}

/// Find the Cage processes (`comm` is `cage`) and the input nodes they hold.
pub fn compositor(root: &InputRoot) -> Option<Compositor> {
    let proc_dir = root.at("proc");
    let mut pids: Vec<u32> = fs::read_dir(&proc_dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.file_name().to_str()?.parse().ok())
        .filter(|pid: &u32| {
            read_trimmed(&proc_dir.join(pid.to_string()).join("comm")).as_deref() == Some("cage")
        })
        .collect();
    if pids.is_empty() {
        return None;
    }
    pids.sort_unstable();
    let mut open = Some(BTreeSet::new());
    for pid in &pids {
        match fs::read_dir(proc_dir.join(pid.to_string()).join("fd")) {
            Ok(fds) => {
                for fd in fds.flatten() {
                    if let Ok(target) = fs::read_link(fd.path()) {
                        let target = target.to_string_lossy().into_owned();
                        if target.starts_with("/dev/input/") {
                            if let Some(set) = open.as_mut() {
                                set.insert(target);
                            }
                        }
                    }
                }
            }
            Err(_) => open = None,
        }
    }
    let btime = boot_time(root);
    let started = pids
        .iter()
        .filter_map(|p| process_start(root, *p, btime))
        .min();
    Some(Compositor {
        pids,
        open,
        started,
    })
}

fn flag(c: &Value, key: &str, default: bool) -> bool {
    c.pointer(&format!("/input/{key}"))
        .and_then(Value::as_bool)
        .unwrap_or(default)
}

/// `display.transform` as a libinput calibration matrix: wlroots' own touch
/// transform for a mapped device (`apply_output_transform` in
/// `types/wlr_cursor.c`), which Cage never applies on the DRM backend because
/// wlroots' libinput backend leaves the touch device unmapped.
pub fn matrix_for(transform: &str) -> Option<&'static str> {
    match transform {
        "90" => Some("0 -1 1 1 0 0"),
        "180" => Some("-1 0 1 0 -1 1"),
        "270" => Some("0 1 0 -1 0 1"),
        _ => None,
    }
}

fn wanted_matrix(c: &Value) -> Option<&'static str> {
    if !flag(c, "rotate_touch_with_display", true) {
        return None;
    }
    matrix_for(
        c.pointer("/display/transform")
            .and_then(Value::as_str)
            .unwrap_or("normal"),
    )
}

/// A `phys` value that can go into a udev match as a literal: no glob or
/// alternation characters, quotes or whitespace.
fn rule_safe(phys: &str) -> bool {
    !phys.is_empty()
        && phys
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || "._:/@+-".contains(ch))
}

/// Mouse nodes that share a touchscreen's `phys`: the compatibility pointer a
/// touchscreen's firmware exposes next to its touch node.
pub fn touch_pointer_candidates(devices: &[Device]) -> Vec<&Device> {
    let touch_phys: BTreeSet<&str> = devices
        .iter()
        .filter(|d| d.kind == "touchscreen" && !d.phys.is_empty())
        .map(|d| d.phys.as_str())
        .collect();
    devices
        .iter()
        .filter(|d| d.kind == "mouse" && touch_phys.contains(d.phys.as_str()))
        .collect()
}

fn of_kind<'a>(devices: &'a [Device], kind: &str) -> Vec<&'a Device> {
    devices.iter().filter(|d| d.kind == kind).collect()
}

/// The rule file the settings ask for, or `None` when no rule is needed.
pub fn rules(c: &Value, devices: &[Device], kiosk_enabled: bool) -> Option<String> {
    const MATCH: &str = r#"ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*""#;
    let mut sections = Vec::new();
    if flag(c, "ignore_touch_mouse_emulation", true) {
        let phys: BTreeSet<&str> = touch_pointer_candidates(devices)
            .into_iter()
            .map(|d| d.phys.as_str())
            .filter(|p| rule_safe(p))
            .collect();
        if !phys.is_empty() {
            let mut s = format!("{SECTION_TOUCH_POINTER}\n");
            for p in phys {
                s += &format!(
                    "{MATCH}, ENV{{ID_INPUT_MOUSE}}==\"1\", ENV{{ID_INPUT_TOUCHSCREEN}}!=\"1\", ATTRS{{phys}}==\"{p}\", ENV{{{IGNORE}}}=\"1\"\n"
                );
            }
            sections.push(s);
        }
    }
    if kiosk_enabled && flag(c, "disable_touchpad_in_kiosk", false) {
        sections.push(format!(
            "{SECTION_TOUCHPAD}\n{MATCH}, ENV{{ID_INPUT_TOUCHPAD}}==\"1\", ENV{{{IGNORE}}}=\"1\"\n"
        ));
    }
    if let Some(m) = wanted_matrix(c) {
        sections.push(format!(
            "{SECTION_TOUCH_MAPPING}\n{MATCH}, ENV{{ID_INPUT_TOUCHSCREEN}}==\"1\", ENV{{{MATRIX}}}=\"{m}\"\n"
        ));
    }
    if sections.is_empty() {
        return None;
    }
    Some(format!(
        "# Managed by kioskctl from the input settings in /etc/kioskctl/config.yaml.\n# Changes here are overwritten; edit the config or use the Management UI.\n\n{}",
        sections.join("\n")
    ))
}

/// What [`apply`] did.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Applied {
    /// The rule file was written or removed.
    pub changed: bool,
    /// The running Cage session was restarted so libinput re-added devices.
    pub session_restarted: bool,
    /// The Cage processes that were running when the rule file changed: they
    /// added their devices under the old rules. Pass them to [`status`].
    pub stale_pids: BTreeSet<u32>,
}

fn write_rules(path: &Path, text: &str) -> Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).with_context(|| format!("create {}", dir.display()))?;
    }
    let tmp = PathBuf::from(format!("{}.tmp", path.display()));
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o644)
        .open(&tmp)
        .with_context(|| format!("write {}", tmp.display()))?;
    f.write_all(text.as_bytes())?;
    f.sync_all()?;
    fs::rename(&tmp, path).with_context(|| format!("write {}", path.display()))?;
    Ok(())
}

/// Bring the managed rule file in line with the settings. When it changes,
/// udev re-evaluates the input devices and, if `restart` is set, a running
/// Cage session is restarted (libinput reads the properties only when it adds
/// a device). A file that already matches is left alone.
pub async fn apply(
    root: &InputRoot,
    c: &Value,
    kiosk_enabled: bool,
    restart: bool,
) -> Result<Applied> {
    let devices = devices(root);
    let want = rules(c, &devices, kiosk_enabled);
    let path = root.rules_path();
    let have = fs::read_to_string(&path).ok();
    if have == want {
        return Ok(Applied::default());
    }
    let put = |text: &Option<String>| -> Result<()> {
        match text {
            Some(text) => write_rules(&path, text),
            None => fs::remove_file(&path).with_context(|| format!("remove {}", path.display())),
        }
    };
    let running = compositor(root).map(|c| c.pids).unwrap_or_default();
    put(&want)?;
    if let Err(e) = reload_udev().await {
        // Put the previous file back, so the next apply sees a difference and
        // tries again instead of taking the rule as applied.
        if let Err(undo) = put(&have) {
            return Err(e.context(format!(
                "and restoring the previous rule file failed: {undo:#}"
            )));
        }
        return Err(e);
    }
    let mut applied = Applied {
        changed: true,
        session_restarted: false,
        stale_pids: running.iter().copied().collect(),
    };
    // `try-restart` leaves a stopped session stopped; it picks up the rule
    // whenever it next starts.
    if restart && !running.is_empty() {
        let service = c
            .pointer("/system/session_service")
            .and_then(Value::as_str)
            .unwrap_or("kioskctl-browser.service");
        crate::system::command("systemctl", &["try-restart", service]).await?;
        applied.session_restarted = true;
    }
    Ok(applied)
}

async fn reload_udev() -> Result<()> {
    crate::system::command("udevadm", &["control", "--reload"]).await?;
    crate::system::command(
        "udevadm",
        &["trigger", "--action=change", "--subsystem-match=input"],
    )
    .await?;
    crate::system::command("udevadm", &["settle", "--timeout=10"]).await?;
    Ok(())
}

fn device_json(d: &Device, comp: Option<&Compositor>) -> Value {
    json!({
        "name": d.name,
        "event": d.event,
        "devnode": d.devnode(),
        "type": d.kind,
        "phys": d.phys,
        "ignored_by_libinput": d.ignored_by_libinput(),
        "calibration_matrix": d.calibration_matrix(),
        "open_in_compositor": open_in(d, comp),
    })
}

fn open_in(d: &Device, comp: Option<&Compositor>) -> Option<bool> {
    comp?.open.as_ref().map(|o| o.contains(&d.devnode()))
}

/// One suppression mode's state, read back from udev and the running Cage.
fn suppression(
    enabled: bool,
    rule_installed: bool,
    candidates: &[&Device],
    comp: Option<&Compositor>,
) -> Value {
    let rows: Vec<Value> = candidates
        .iter()
        .map(|d| {
            let ignored = d.ignored_by_libinput();
            let open = open_in(d, comp);
            let suppressed = open.map(|o| ignored && !o);
            json!({
                "name": d.name, "event": d.event, "phys": d.phys,
                "ignored_by_libinput": ignored,
                "open_in_compositor": open,
                "suppressed": suppressed,
                "rule_safe_phys": rule_safe(&d.phys),
            })
        })
        .collect();
    let active = rows
        .iter()
        .filter(|r| r["suppressed"] == json!(true))
        .count();
    let ignored = candidates
        .iter()
        .filter(|d| d.ignored_by_libinput())
        .count();
    let n = candidates.len();
    let state = if n == 0 {
        if enabled { "no_devices" } else { "off" }
    } else if !enabled {
        if ignored == 0 {
            "off"
        } else {
            "suppressed_outside_kioskctl"
        }
    } else if ignored < n {
        "not_applied"
    } else if comp.is_none() {
        "waiting_for_compositor"
    } else if comp.and_then(|c| c.open.as_ref()).is_none() {
        "unknown"
    } else if active == n {
        "active"
    } else {
        "pending_restart"
    };
    json!({
        "enabled": enabled,
        "state": state,
        "rule_installed": rule_installed,
        "candidates": rows,
        "active_count": active,
    })
}

fn modified(p: &Path) -> Option<u64> {
    fs::metadata(p)
        .ok()?
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d: Duration| d.as_secs())
}

/// The real Input Suppression and touch-mapping state, for the status and
/// diagnostics.
///
/// `stale_pids` are Cage processes known to have started before the current
/// rule file (from [`Applied::stale_pids`]); without that record, the rule
/// file's time is compared with Cage's start time.
pub fn status(
    root: &InputRoot,
    c: &Value,
    kiosk_enabled: bool,
    stale_pids: &BTreeSet<u32>,
) -> Value {
    let devices = devices(root);
    let comp = compositor(root);
    let comp = comp.as_ref();
    let rules_path = root.rules_path();
    let installed = fs::read_to_string(&rules_path).unwrap_or_default();
    let has = |section: &str| installed.lines().any(|l| l == section);

    let touch_pointer = suppression(
        flag(c, "ignore_touch_mouse_emulation", true),
        has(SECTION_TOUCH_POINTER),
        &touch_pointer_candidates(&devices),
        comp,
    );
    let configured_touchpad = flag(c, "disable_touchpad_in_kiosk", false);
    let mut touchpad = suppression(
        configured_touchpad && kiosk_enabled,
        has(SECTION_TOUCHPAD),
        &of_kind(&devices, "touchpad"),
        comp,
    );
    touchpad["configured"] = json!(configured_touchpad);
    touchpad["kiosk_enabled"] = json!(kiosk_enabled);

    let touchscreens = of_kind(&devices, "touchscreen");
    let transform = c
        .pointer("/display/transform")
        .and_then(Value::as_str)
        .unwrap_or("normal");
    let mapping_enabled = flag(c, "rotate_touch_with_display", true);
    let want = wanted_matrix(c);
    let active_matrices: BTreeMap<&str, &str> = touchscreens
        .iter()
        .filter_map(|d| Some((d.event.as_str(), d.calibration_matrix()?)))
        .collect();
    let all_match = touchscreens.iter().all(|d| d.calibration_matrix() == want);
    // A Cage that was running when the rules changed loaded the old matrix.
    // Without that record (the Agent restarted since), a rule file written
    // more than a second after Cage started counts as newer; start times are
    // only known to the second.
    let stale = comp.map(|c| c.pids.iter().any(|p| stale_pids.contains(p))) == Some(true);
    let rules_newer = stale
        || match (modified(&rules_path), comp.and_then(|c| c.started)) {
            (Some(m), Some(s)) => m > s + 1,
            _ => false,
        };
    let mapping_state = if touchscreens.is_empty() {
        if mapping_enabled { "no_devices" } else { "off" }
    } else if want.is_none() {
        // No matrix of ours is needed; one from hwdb is the device's own.
        if mapping_enabled { "not_needed" } else { "off" }
    } else if !all_match {
        "not_applied"
    } else if comp.is_none() {
        "waiting_for_compositor"
    } else if rules_newer {
        "pending_restart"
    } else {
        "active"
    };

    json!({
        "input_devices": devices.iter().map(|d| device_json(d, comp)).collect::<Vec<_>>(),
        "touch_pointer_suppression": touch_pointer,
        "touchpad_suppression": touchpad,
        "touch_mapping": {
            "enabled": mapping_enabled,
            "state": mapping_state,
            "transform": transform,
            "matrix": want,
            "rule_installed": has(SECTION_TOUCH_MAPPING),
            "touchscreens": touchscreens.iter().map(|d| json!({"name": d.name, "event": d.event})).collect::<Vec<_>>(),
            "active_matrices": active_matrices,
        },
        "input_suppression": {
            "compositor": {
                "name": "cage",
                "running": comp.is_some(),
                "pids": comp.map(|c| c.pids.clone()).unwrap_or_default(),
                "open_devices_readable": comp.map(|c| c.open.is_some()),
                "started_at": comp.and_then(|c| c.started),
            },
            "mechanism": "udev LIBINPUT_IGNORE_DEVICE / LIBINPUT_CALIBRATION_MATRIX, read by Cage's libinput when it adds a device",
            "rules_file": format!("/{RULES_FILE}"),
            "rules_installed": !installed.is_empty(),
            "covers": "physical input devices handled by libinput (evdev)",
            "not_enforced": NOT_ENFORCED,
            "checked_at": SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0),
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// wlroots' `apply_output_transform` (types/wlr_cursor.c) for the three
    /// rotations, written out by hand from the source.
    fn wlroots(transform: &str, x: f64, y: f64) -> (f64, f64) {
        match transform {
            "90" => (1.0 - y, x),
            "180" => (1.0 - x, 1.0 - y),
            "270" => (y, 1.0 - x),
            _ => (x, y),
        }
    }

    #[test]
    fn the_calibration_matrix_matches_wlroots_touch_transform() {
        for t in ["90", "180", "270"] {
            let m: Vec<f64> = matrix_for(t)
                .unwrap()
                .split(' ')
                .map(|v| v.parse().unwrap())
                .collect();
            for (x, y) in [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (0.25, 0.75)] {
                let got = (m[0] * x + m[1] * y + m[2], m[3] * x + m[4] * y + m[5]);
                assert_eq!(got, wlroots(t, x, y), "transform {t} at ({x},{y})");
            }
        }
        assert_eq!(matrix_for("normal"), None);
    }

    #[test]
    fn a_phys_that_is_not_a_plain_literal_is_never_written_into_a_rule() {
        assert!(rule_safe("usb-0000:00:14.0-1/input0"));
        for bad in [
            "", "a*b", "a?b", "a[b]", "a|b", "a\"b", "a b", "a\nb", "a\\b",
        ] {
            assert!(!rule_safe(bad), "{bad:?}");
        }
    }
}
