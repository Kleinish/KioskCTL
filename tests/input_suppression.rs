//! Input Suppression through the Management API (#14, ADR-0004).
//!
//! Each test starts the real `kioskctl serve` over HTTPS with a fixture Kiosk:
//! `sys/class/input` and `run/udev/data` give the input devices as the kernel
//! and udev report them, and `proc/<pid>` is a running Cage with the input
//! nodes it holds open. The Agent writes the managed udev rule under the same
//! root. `udevadm`, `systemctl`, `runuser` and `wlr-randr` are stand-ins that
//! log their arguments (tests/input-fixtures/bin).
//!
//! The tests change the fixture between requests to play udev's part (a
//! property appears once the rule is applied) and Cage's (a restarted Cage no
//! longer holds an ignored node). What the Agent reports must follow.

use std::{
    io::{BufRead, BufReader},
    net::{IpAddr, TcpListener, UdpSocket},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{OnceLock, mpsc},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use serde_json::{Value, json};

const TOKEN: &str = "test-admin-token-input-14";
const START_TIMEOUT: Duration = Duration::from_secs(30);
const TOUCH_PHYS: &str = "usb-0000:00:14.0-7/input0";

/// One installer-made TLS pair per test run (as in management_tls.rs).
fn pair() -> &'static Path {
    static PAIR: OnceLock<PathBuf> = OnceLock::new();
    PAIR.get_or_init(|| {
        let tmp = Path::new(env!("CARGO_TARGET_TMPDIR"));
        for old in std::fs::read_dir(tmp).into_iter().flatten().flatten() {
            let name = old.file_name().to_string_lossy().into_owned();
            if let Some(pid) = name.strip_prefix("input-suppression-") {
                if !Path::new("/proc").join(pid).exists() {
                    let _ = std::fs::remove_dir_all(old.path());
                }
            }
        }
        let dir = tmp.join(format!("input-suppression-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let status = Command::new("openssl")
            .args(["req", "-x509", "-newkey", "rsa:2048", "-keyout"])
            .arg(dir.join("server.key"))
            .arg("-out")
            .arg(dir.join("server.crt"))
            .args(["-days", "365", "-nodes", "-subj", "/CN=kioskctl"])
            .stderr(Stdio::null())
            .status()
            .expect("these tests need the openssl command, as the installer does");
        assert!(status.success(), "openssl req failed");
        dir
    })
}

fn lan_ip() -> IpAddr {
    let s = UdpSocket::bind("0.0.0.0:0").unwrap();
    s.connect("192.0.2.1:9")
        .expect("these tests need a non-loopback IPv4 interface");
    let ip = s.local_addr().unwrap().ip();
    assert!(!ip.is_loopback() && !ip.is_unspecified(), "got {ip}");
    ip
}

fn free_port() -> u16 {
    TcpListener::bind("0.0.0.0:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
}

/// A fixture Kiosk: devices, udev database, processes, and the stand-ins.
struct Kiosk {
    dir: tempfile::TempDir,
}

impl Kiosk {
    fn new() -> Kiosk {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("bin");
        std::fs::create_dir(&bin).unwrap();
        let stubs = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/input-fixtures/bin");
        for tool in ["udevadm", "systemctl", "runuser", "wlr-randr"] {
            std::os::unix::fs::symlink(stubs.join(tool), bin.join(tool)).unwrap();
        }
        for d in ["root/sys/class/input", "root/run/udev/data", "root/proc"] {
            std::fs::create_dir_all(dir.path().join(d)).unwrap();
        }
        let kiosk = Kiosk { dir };
        kiosk.write("proc/stat", "cpu  1 2 3\nbtime 1000\n");
        kiosk
    }
    fn root(&self) -> PathBuf {
        self.dir.path().join("root")
    }
    fn write(&self, rel: &str, text: &str) {
        let p = self.root().join(rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, text).unwrap();
    }
    /// An evdev node, and its udev database entry when `props` is `Some`.
    fn device(&self, event: &str, name: &str, phys: &str, props: Option<&[&str]>) {
        let minor = 64 + event.trim_start_matches("event").parse::<u32>().unwrap();
        let sys = format!("sys/class/input/{event}");
        self.write(&format!("{sys}/dev"), &format!("13:{minor}\n"));
        self.write(&format!("{sys}/device/name"), &format!("{name}\n"));
        self.write(&format!("{sys}/device/phys"), &format!("{phys}\n"));
        if let Some(props) = props {
            self.udev(event, props);
        }
    }
    /// Replace a node's udev database entry, as udev does when it re-runs
    /// the rules.
    fn udev(&self, event: &str, props: &[&str]) {
        let minor = 64 + event.trim_start_matches("event").parse::<u32>().unwrap();
        let mut text = String::from("I:12345\n");
        for p in props {
            text += &format!("E:{p}\n");
        }
        text += "G:seat\nV:1\n";
        self.write(&format!("run/udev/data/c13:{minor}"), &text);
    }
    /// A kiosk with a keyboard, a touchscreen with its compatibility mouse
    /// node, a separate USB mouse, a touchpad, and a node udev never
    /// classified.
    fn kiosk_devices(&self) {
        self.device(
            "event4",
            "AT Translated Set 2 keyboard",
            "isa0060/serio0/input0",
            Some(&["ID_INPUT=1", "ID_INPUT_KEY=1", "ID_INPUT_KEYBOARD=1"]),
        );
        self.device(
            "event5",
            "ILITEK ILITEK-TP",
            TOUCH_PHYS,
            Some(&["ID_INPUT=1", "ID_INPUT_TOUCHSCREEN=1"]),
        );
        self.device(
            "event6",
            "ILITEK ILITEK-TP Mouse",
            TOUCH_PHYS,
            Some(&["ID_INPUT=1", "ID_INPUT_MOUSE=1"]),
        );
        self.device(
            "event7",
            "Logitech USB Optical Mouse",
            "usb-0000:00:14.0-2/input0",
            Some(&["ID_INPUT=1", "ID_INPUT_MOUSE=1"]),
        );
        self.device(
            "event8",
            "SYNA7DB5:01 06CB:CD41 Touchpad",
            "i2c-SYNA7DB5:01",
            Some(&["ID_INPUT=1", "ID_INPUT_TOUCHPAD=1"]),
        );
        self.device("event9", "Video Bus", "LNXVIDEO/video/input0", None);
    }
    /// A running Cage holding `open` (`event5` ...), started at
    /// `started` seconds since the epoch.
    fn cage(&self, pid: u32, open: &[&str], started: u64) {
        let dir = self.root().join(format!("proc/{pid}"));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("fd")).unwrap();
        std::fs::write(dir.join("comm"), "cage\n").unwrap();
        // starttime (field 22) in clock ticks after btime (1000).
        let ticks = (started - 1000) * clock_ticks();
        std::fs::write(
            dir.join("stat"),
            format!("{pid} (cage) S {}{ticks} 0 0\n", "0 ".repeat(18)),
        )
        .unwrap();
        std::os::unix::fs::symlink("/dev/null", dir.join("fd/0")).unwrap();
        for (i, event) in open.iter().enumerate() {
            std::os::unix::fs::symlink(
                format!("/dev/input/{event}"),
                dir.join(format!("fd/{}", i + 10)),
            )
            .unwrap();
        }
    }
    fn stop_cage(&self, pid: u32) {
        std::fs::remove_dir_all(self.root().join(format!("proc/{pid}"))).unwrap();
    }
    fn rules(&self) -> Option<String> {
        std::fs::read_to_string(self.root().join("etc/udev/rules.d/99-kioskctl-input.rules")).ok()
    }
    fn calls(&self) -> String {
        std::fs::read_to_string(self.dir.path().join("calls.log")).unwrap_or_default()
    }
    fn clear_calls(&self) {
        let _ = std::fs::remove_file(self.dir.path().join("calls.log"));
    }
    fn marker(&self) -> PathBuf {
        self.dir.path().join("kiosk.enabled")
    }
    fn config_path(&self) -> PathBuf {
        self.dir.path().join("config.yaml")
    }
    fn config(&self) -> serde_yaml::Value {
        serde_yaml::from_str(&std::fs::read_to_string(self.config_path()).unwrap()).unwrap()
    }
}

fn clock_ticks() -> u64 {
    let out = Command::new("getconf").arg("CLK_TCK").output().unwrap();
    String::from_utf8_lossy(&out.stdout).trim().parse().unwrap()
}

struct Agent {
    child: Child,
    port: u16,
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Start the Agent on `kiosk` with extra config (YAML at the root level).
fn start(kiosk: &Kiosk, extra: &str) -> Agent {
    for _ in 0..3 {
        let port = free_port();
        let plugins = kiosk.dir.path().join("plugins.d");
        std::fs::create_dir_all(&plugins).unwrap();
        std::fs::write(
            kiosk.config_path(),
            format!(
                "version: 13\nadmin:\n  host: 0.0.0.0\n  port: {port}\n  auth:\n    enabled: true\n    token: {TOKEN}\nplugins:\n  directory: '{}'\nsystem:\n  enabled_marker: '{}'\n{extra}",
                plugins.display(),
                kiosk.marker().display()
            ),
        )
        .unwrap();
        let path = format!(
            "{}:{}",
            kiosk.dir.path().join("bin").display(),
            std::env::var("PATH").unwrap_or_default()
        );
        let mut child = Command::new(env!("CARGO_BIN_EXE_kioskctl"))
            .arg("--config")
            .arg(kiosk.config_path())
            .arg("serve")
            .env("KIOSKCTL_TLS_DIR", pair())
            .env("KIOSKCTL_INPUT_ROOT", kiosk.root())
            .env("PATH", path)
            .env_remove("RUST_LOG")
            .current_dir(env!("CARGO_MANIFEST_DIR"))
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let (tx, rx) = mpsc::channel();
        let pipe = child.stderr.take().unwrap();
        std::thread::spawn(move || {
            let mut all = String::new();
            for line in BufReader::new(pipe).lines().map_while(Result::ok) {
                if line.contains("listening on") {
                    let _ = tx.send(Ok(()));
                }
                all += &(line + "\n");
            }
            let _ = tx.send(Err(all));
        });
        let deadline = Instant::now() + START_TIMEOUT;
        loop {
            match rx.recv_timeout(Duration::from_millis(50)) {
                Ok(Ok(())) => return Agent { child, port },
                Ok(Err(stderr)) if stderr.contains("Error: bind ") => break,
                Ok(Err(stderr)) => panic!("Agent did not start; stderr:\n{stderr}"),
                Err(_) if Instant::now() > deadline => panic!("Agent did not start in time"),
                Err(_) => {}
            }
        }
        let _ = child.wait();
    }
    panic!("no free port for the Agent")
}

fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap()
}

fn base(agent: &Agent) -> String {
    format!("https://{}:{}", lan_ip(), agent.port)
}

async fn status(agent: &Agent) -> Value {
    let r = client()
        .get(format!("{}/api/status", base(agent)))
        .header("X-API-Key", TOKEN)
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
    r.json().await.unwrap()
}

async fn post(agent: &Agent, path: &str, body: Value) -> (u16, Value) {
    let r = client()
        .post(format!("{}/api/{path}", base(agent)))
        .header("X-API-Key", TOKEN)
        .json(&body)
        .send()
        .await
        .unwrap();
    let code = r.status().as_u16();
    (code, r.json().await.unwrap_or(Value::Null))
}

fn events(list: &Value) -> Vec<String> {
    list.as_array()
        .unwrap()
        .iter()
        .map(|d| d["event"].as_str().unwrap().to_owned())
        .collect()
}

const APPLY_CALLS: &str = "udevadm control --reload\nudevadm trigger --action=change --subsystem-match=input\nudevadm settle --timeout=10\n";

#[tokio::test(flavor = "multi_thread")]
async fn the_status_lists_the_kiosks_input_devices_as_udev_classifies_them() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    let agent = start(&kiosk, "");

    let denied = client()
        .get(format!("{}/api/status", base(&agent)))
        .send()
        .await
        .unwrap();
    assert_eq!(denied.status(), 401);

    let s = status(&agent).await;
    let devices = s["input_devices"].as_array().unwrap();
    let kinds: Vec<(&str, &str, &str)> = devices
        .iter()
        .map(|d| {
            (
                d["event"].as_str().unwrap(),
                d["type"].as_str().unwrap(),
                d["name"].as_str().unwrap(),
            )
        })
        .collect();
    assert_eq!(
        kinds,
        [
            ("event4", "keyboard", "AT Translated Set 2 keyboard"),
            ("event5", "touchscreen", "ILITEK ILITEK-TP"),
            ("event6", "mouse", "ILITEK ILITEK-TP Mouse"),
            ("event7", "mouse", "Logitech USB Optical Mouse"),
            ("event8", "touchpad", "SYNA7DB5:01 06CB:CD41 Touchpad"),
            ("event9", "other", "Video Bus"),
        ]
    );
    assert_eq!(devices[1]["devnode"], "/dev/input/event5");
    assert_eq!(devices[1]["phys"], TOUCH_PHYS);
    // Cage is not running, so whether it holds a node is unknown, not "no".
    assert_eq!(devices[1]["open_in_compositor"], Value::Null);

    // Only the mouse node that shares the touchscreen's phys is a
    // touch-pointer candidate; the USB mouse is not.
    assert_eq!(
        events(&s["touch_pointer_suppression"]["candidates"]),
        ["event6"]
    );
    assert_eq!(events(&s["touchpad_suppression"]["candidates"]), ["event8"]);
    assert_eq!(
        s["touch_mapping"]["touchscreens"],
        json!([{"name": "ILITEK ILITEK-TP", "event": "event5"}])
    );

    // The limits of stock Cage are part of the status.
    let lim = &s["input_suppression"];
    assert_eq!(lim["compositor"]["name"], "cage");
    assert_eq!(lim["compositor"]["running"], false);
    assert_eq!(
        lim["rules_file"],
        "/etc/udev/rules.d/99-kioskctl-input.rules"
    );
    let not_enforced = lim["not_enforced"].to_string();
    assert!(
        not_enforced.contains("zwlr_virtual_pointer_manager_v1"),
        "{lim}"
    );
    assert!(not_enforced.contains("input group"), "{lim}");

    // The same devices are in the diagnostics.
    let d: Value = client()
        .get(format!("{}/api/diagnostics", base(&agent)))
        .header("X-API-Key", TOKEN)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(d["input_devices"], s["input_devices"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn touch_pointer_suppression_is_active_only_once_udev_ignores_the_node_and_cage_no_longer_holds_it()
 {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    kiosk.cage(
        4242,
        &["event4", "event5", "event6", "event7", "event8"],
        now() - 60,
    );
    let agent = start(&kiosk, "");

    // The default (ignore_touch_mouse_emulation: true) is applied at start:
    // one rule for the touchscreen's phys, udev re-run, the session restarted.
    let rules = kiosk.rules().expect("rule file written at start");
    assert!(
        rules.contains(&format!(
            r#"ENV{{ID_INPUT_MOUSE}}=="1", ENV{{ID_INPUT_TOUCHSCREEN}}!="1", ATTRS{{phys}}=="{TOUCH_PHYS}", ENV{{LIBINPUT_IGNORE_DEVICE}}="1""#
        )),
        "{rules}"
    );
    assert!(
        !rules.contains("usb-0000:00:14.0-2"),
        "USB mouse matched:\n{rules}"
    );
    assert_eq!(
        kiosk.calls(),
        format!("{APPLY_CALLS}systemctl try-restart kioskctl-browser.service\n")
    );

    // udev has not set the property (yet): the rule is in place, the device
    // is not suppressed.
    let tp = &status(&agent).await["touch_pointer_suppression"];
    assert_eq!(tp["enabled"], true);
    assert_eq!(tp["rule_installed"], true);
    assert_eq!(tp["state"], "not_applied");
    assert_eq!(tp["active_count"], 0);

    // udev has applied it, but this Cage opened the node before that.
    kiosk.udev(
        "event6",
        &["ID_INPUT=1", "ID_INPUT_MOUSE=1", "LIBINPUT_IGNORE_DEVICE=1"],
    );
    let tp = &status(&agent).await["touch_pointer_suppression"];
    assert_eq!(tp["state"], "pending_restart");
    assert_eq!(tp["candidates"][0]["ignored_by_libinput"], true);
    assert_eq!(tp["candidates"][0]["open_in_compositor"], true);
    assert_eq!(tp["candidates"][0]["suppressed"], false);
    assert_eq!(tp["active_count"], 0);

    // Cage is stopped: nothing is suppressed right now.
    kiosk.stop_cage(4242);
    let tp = &status(&agent).await["touch_pointer_suppression"];
    assert_eq!(tp["state"], "waiting_for_compositor");
    assert_eq!(tp["candidates"][0]["suppressed"], Value::Null);

    // The restarted Cage did not open the ignored node: suppressed.
    kiosk.cage(4300, &["event4", "event5", "event7", "event8"], now());
    let s = status(&agent).await;
    let tp = &s["touch_pointer_suppression"];
    assert_eq!(tp["state"], "active");
    assert_eq!(tp["active_count"], 1);
    assert_eq!(tp["candidates"][0]["suppressed"], true);
    let mouse = &s["input_devices"][2];
    assert_eq!(mouse["event"], "event6");
    assert_eq!(mouse["open_in_compositor"], false);
    // The USB mouse is untouched and still open in Cage.
    assert_eq!(s["input_devices"][3]["ignored_by_libinput"], false);
    assert_eq!(s["input_devices"][3]["open_in_compositor"], true);
    assert_eq!(s["input_suppression"]["compositor"]["pids"], json!([4300]));
}

#[tokio::test(flavor = "multi_thread")]
async fn turning_a_mode_off_removes_its_rule_and_restarts_the_running_session() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    kiosk.cage(4242, &["event5"], now() - 60);
    let agent = start(&kiosk, "");
    assert!(kiosk.rules().is_some());
    kiosk.clear_calls();

    let (code, r) = post(
        &agent,
        "input/config",
        json!({"ignore_touch_mouse_emulation": false}),
    )
    .await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(r["session_restarted"], true);
    assert_eq!(r["input"]["rules_changed"], true);
    assert_eq!(kiosk.rules(), None, "no rule is needed any more");
    assert_eq!(
        kiosk.calls(),
        format!("{APPLY_CALLS}systemctl try-restart kioskctl-browser.service\n")
    );
    assert_eq!(r["input"]["touch_pointer_suppression"]["enabled"], false);
    assert_eq!(r["input"]["touch_pointer_suppression"]["state"], "off");
    assert_eq!(
        kiosk.config()["input"]["ignore_touch_mouse_emulation"],
        serde_yaml::Value::Bool(false)
    );

    // The same settings again change nothing and restart nothing.
    kiosk.clear_calls();
    let (code, r) = post(
        &agent,
        "input/config",
        json!({"ignore_touch_mouse_emulation": false}),
    )
    .await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(r["session_restarted"], false);
    assert_eq!(kiosk.calls(), "");

    // A node still ignored by udev while the mode is off is reported, not
    // hidden (for example a rule left by an older release).
    kiosk.udev(
        "event6",
        &["ID_INPUT=1", "ID_INPUT_MOUSE=1", "LIBINPUT_IGNORE_DEVICE=1"],
    );
    let tp = &status(&agent).await["touch_pointer_suppression"];
    assert_eq!(tp["state"], "suppressed_outside_kioskctl");
    assert_eq!(tp["active_count"], 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_touchpad_is_suppressed_only_while_kiosk_mode_is_enabled() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    let agent = start(
        &kiosk,
        "input:\n  ignore_touch_mouse_emulation: false\n  disable_touchpad_in_kiosk: true\n",
    );
    // Kiosk mode is off: no rule, the mode is not enabled.
    assert_eq!(kiosk.rules(), None);
    let s = status(&agent).await;
    assert_eq!(s["touchpad_suppression"]["configured"], true);
    assert_eq!(s["touchpad_suppression"]["kiosk_enabled"], false);
    assert_eq!(s["touchpad_suppression"]["enabled"], false);
    assert_eq!(s["touchpad_suppression"]["state"], "off");

    let (code, r) = post(&agent, "kiosk/enable", json!({})).await;
    assert_eq!(code, 200, "{r}");
    let rules = kiosk.rules().expect("touchpad rule");
    assert!(
        rules.contains(r#"ENV{ID_INPUT_TOUCHPAD}=="1", ENV{LIBINPUT_IGNORE_DEVICE}="1""#),
        "{rules}"
    );
    // udev re-runs first, then the session starts with the rule in place.
    assert_eq!(
        kiosk.calls(),
        format!("{APPLY_CALLS}systemctl enable --now kioskctl-browser.service\n")
    );
    kiosk.udev(
        "event8",
        &[
            "ID_INPUT=1",
            "ID_INPUT_TOUCHPAD=1",
            "LIBINPUT_IGNORE_DEVICE=1",
        ],
    );
    kiosk.cage(4500, &["event4", "event5", "event6", "event7"], now());
    let tp = &status(&agent).await["touchpad_suppression"];
    assert_eq!(tp["enabled"], true);
    assert_eq!(tp["state"], "active");
    assert_eq!(tp["active_count"], 1);

    kiosk.stop_cage(4500);
    kiosk.clear_calls();
    let (code, r) = post(&agent, "kiosk/disable", json!({})).await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(kiosk.rules(), None, "touchpad rule left behind");
    assert_eq!(
        kiosk.calls(),
        format!("{APPLY_CALLS}systemctl stop kioskctl-browser.service\n")
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn the_display_form_saves_input_settings_under_input_and_rotates_touch_with_the_display() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    // Started in the same second as the rule will be written, so only the
    // Agent's record of the running Cage can tell that it predates the rule.
    kiosk.cage(4242, &["event5"], now());
    let agent = start(&kiosk, "input:\n  ignore_touch_mouse_emulation: false\n");
    assert_eq!(kiosk.rules(), None);
    let s = status(&agent).await;
    assert_eq!(s["touch_mapping"]["state"], "not_needed");
    // A matrix from hwdb is the device's own, not a missing rule of ours.
    kiosk.udev(
        "event5",
        &[
            "ID_INPUT=1",
            "ID_INPUT_TOUCHSCREEN=1",
            "LIBINPUT_CALIBRATION_MATRIX=1 0 0 0 1 0",
        ],
    );
    assert_eq!(status(&agent).await["touch_mapping"]["state"], "not_needed");

    // The Management UI's display form (web/app.js) sends these keys.
    let (code, r) = post(
        &agent,
        "display/config",
        json!({"output": "auto", "transform": "90", "scale": 1.0,
               "rotate_touch_with_display": true,
               "ignore_touch_mouse_emulation": false,
               "disable_touchpad_in_kiosk": true}),
    )
    .await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(r["session_restarted"], true);
    let cfg = kiosk.config();
    assert_eq!(cfg["display"]["transform"], serde_yaml::Value::from("90"));
    for key in [
        "rotate_touch_with_display",
        "ignore_touch_mouse_emulation",
        "disable_touchpad_in_kiosk",
    ] {
        assert!(cfg["display"].get(key).is_none(), "display.{key} saved");
    }
    assert_eq!(
        cfg["input"]["rotate_touch_with_display"],
        serde_yaml::Value::Bool(true)
    );
    assert_eq!(
        cfg["input"]["disable_touchpad_in_kiosk"],
        serde_yaml::Value::Bool(true)
    );
    // The running config has it under `input` too (kiosk mode is off, so no
    // touchpad rule yet).
    let tp = &r["input"]["touchpad_suppression"];
    assert_eq!(tp["configured"], true);
    assert_eq!(tp["enabled"], false);
    let rules = kiosk.rules().expect("calibration rule");
    assert!(
        rules.contains(
            r#"ENV{ID_INPUT_TOUCHSCREEN}=="1", ENV{LIBINPUT_CALIBRATION_MATRIX}="0 -1 1 1 0 0""#
        ),
        "{rules}"
    );
    // wlr-randr rotates the output first, then the session restarts.
    let calls = kiosk.calls();
    let randr = calls
        .find("wlr-randr --output HDMI-A-1 --transform 90")
        .expect(&calls);
    let restart = calls.find("systemctl try-restart").expect(&calls);
    assert!(randr < restart, "{calls}");

    let tm = &r["input"]["touch_mapping"];
    assert_eq!(tm["matrix"], "0 -1 1 1 0 0");
    assert_eq!(tm["state"], "not_applied");
    kiosk.udev(
        "event5",
        &[
            "ID_INPUT=1",
            "ID_INPUT_TOUCHSCREEN=1",
            "LIBINPUT_CALIBRATION_MATRIX=0 -1 1 1 0 0",
        ],
    );
    // This Cage started before the rule was written.
    let tm = &status(&agent).await["touch_mapping"];
    assert_eq!(tm["state"], "pending_restart");
    assert_eq!(tm["active_matrices"], json!({"event5": "0 -1 1 1 0 0"}));
    kiosk.stop_cage(4242);
    kiosk.cage(4600, &["event5"], now() + 5);
    assert_eq!(status(&agent).await["touch_mapping"]["state"], "active");

    // Turning rotation off removes the matrix rule.
    let (code, r) = post(
        &agent,
        "input/config",
        json!({"rotate_touch_with_display": false}),
    )
    .await;
    assert_eq!(code, 200, "{r}");
    assert_eq!(kiosk.rules(), None);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_non_boolean_input_setting_is_rejected_and_nothing_is_written() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    let agent = start(&kiosk, "input:\n  ignore_touch_mouse_emulation: false\n");
    let before = std::fs::read_to_string(kiosk.config_path()).unwrap();
    kiosk.clear_calls();
    let (code, r) = post(
        &agent,
        "input/config",
        json!({"disable_touchpad_in_kiosk": "yes"}),
    )
    .await;
    assert_eq!(code, 400, "{r}");
    assert!(
        r["detail"]
            .as_str()
            .unwrap()
            .contains("input.disable_touchpad_in_kiosk must be true or false"),
        "{r}"
    );
    assert_eq!(
        std::fs::read_to_string(kiosk.config_path()).unwrap(),
        before
    );
    assert_eq!(kiosk.rules(), None);
    assert_eq!(kiosk.calls(), "");
    // Nor is it kept in the running config.
    assert_eq!(
        status(&agent).await["input_config"]["disable_touchpad_in_kiosk"],
        false
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_candidate_that_cannot_be_matched_safely_is_never_reported_as_suppressed() {
    let kiosk = Kiosk::new();
    // A touchscreen and its mouse node whose phys has a udev glob character.
    let odd = "usb-0000:00:14.0-7*/input0";
    kiosk.device(
        "event5",
        "Odd Touch",
        odd,
        Some(&["ID_INPUT=1", "ID_INPUT_TOUCHSCREEN=1"]),
    );
    kiosk.device(
        "event6",
        "Odd Touch Mouse",
        odd,
        Some(&["ID_INPUT=1", "ID_INPUT_MOUSE=1"]),
    );
    kiosk.cage(4242, &["event5", "event6"], now() - 60);
    let agent = start(&kiosk, "");
    assert_eq!(kiosk.rules(), None, "no rule may carry {odd:?}");
    let tp = &status(&agent).await["touch_pointer_suppression"];
    assert_eq!(tp["candidates"][0]["rule_safe_phys"], false);
    assert_eq!(tp["state"], "not_applied");
    assert_eq!(tp["active_count"], 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_failed_udev_reload_is_reported_and_the_session_is_not_restarted() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    kiosk.cage(4242, &["event5", "event6"], now() - 60);
    let agent = start(&kiosk, "input:\n  ignore_touch_mouse_emulation: false\n");
    std::fs::write(kiosk.dir.path().join("udevadm-fails"), "").unwrap();
    kiosk.clear_calls();
    let (code, r) = post(
        &agent,
        "input/config",
        json!({"ignore_touch_mouse_emulation": true}),
    )
    .await;
    assert_eq!(code, 400, "{r}");
    assert!(
        r["detail"].as_str().unwrap().contains("udevadm failed"),
        "{r}"
    );
    assert!(!kiosk.calls().contains("systemctl"), "{}", kiosk.calls());
    // The rule file is put back as it was, so the next apply tries again,
    // and the status tells the truth: enabled, nothing suppressed.
    assert_eq!(kiosk.rules(), None);
    let tp = &status(&agent).await["touch_pointer_suppression"];
    assert_eq!(tp["enabled"], true);
    assert_eq!(tp["rule_installed"], false);
    assert_eq!(tp["state"], "not_applied");
    std::fs::remove_file(kiosk.dir.path().join("udevadm-fails")).unwrap();
    kiosk.clear_calls();
    let (code, r) = post(
        &agent,
        "input/config",
        json!({"ignore_touch_mouse_emulation": true}),
    )
    .await;
    assert_eq!(code, 200, "{r}");
    assert!(kiosk.rules().is_some());
    assert_eq!(
        kiosk.calls(),
        format!("{APPLY_CALLS}systemctl try-restart kioskctl-browser.service\n")
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn after_an_agent_restart_a_cage_older_than_the_rule_file_is_still_pending() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    kiosk.udev(
        "event5",
        &[
            "ID_INPUT=1",
            "ID_INPUT_TOUCHSCREEN=1",
            "LIBINPUT_CALIBRATION_MATRIX=-1 0 1 0 -1 1",
        ],
    );
    kiosk.cage(4242, &["event5"], now() - 60);
    let extra = "display:\n  transform: \"180\"\ninput:\n  ignore_touch_mouse_emulation: false\n";
    let first = start(&kiosk, extra);
    assert!(
        kiosk
            .rules()
            .unwrap()
            .contains("LIBINPUT_CALIBRATION_MATRIX}=\"-1 0 1 0 -1 1\"")
    );
    assert_eq!(
        status(&first).await["touch_mapping"]["state"],
        "pending_restart"
    );
    drop(first);

    // A new Agent finds the rule file already right and restarts nothing; it
    // knows only the start times, and this Cage predates the file.
    kiosk.clear_calls();
    let second = start(&kiosk, extra);
    assert_eq!(kiosk.calls(), "");
    assert_eq!(
        status(&second).await["touch_mapping"]["state"],
        "pending_restart"
    );
    kiosk.stop_cage(4242);
    kiosk.cage(4300, &["event5"], now() + 5);
    assert_eq!(status(&second).await["touch_mapping"]["state"], "active");
}

#[tokio::test(flavor = "multi_thread")]
async fn input_settings_an_older_ui_saved_under_display_are_read_from_there() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    let agent = start(&kiosk, "display:\n  ignore_touch_mouse_emulation: false\n");
    assert_eq!(kiosk.rules(), None);
    let s = status(&agent).await;
    assert_eq!(s["touch_pointer_suppression"]["enabled"], false);
    assert_eq!(s["input_config"]["ignore_touch_mouse_emulation"], false);
    assert_eq!(
        s["display_config"].get("ignore_touch_mouse_emulation"),
        None
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn kiosk_mode_is_enabled_even_when_the_input_rules_cannot_be_applied() {
    let kiosk = Kiosk::new();
    kiosk.kiosk_devices();
    let agent = start(
        &kiosk,
        "input:\n  ignore_touch_mouse_emulation: false\n  disable_touchpad_in_kiosk: true\n",
    );
    std::fs::write(kiosk.dir.path().join("udevadm-fails"), "").unwrap();
    kiosk.clear_calls();
    let (code, r) = post(&agent, "kiosk/enable", json!({})).await;
    assert_eq!(code, 400, "{r}");
    let detail = r["detail"].as_str().unwrap();
    assert!(
        detail.contains(
            "kiosk mode is enabled and the Browser started, but the input settings were not applied"
        ),
        "{r}"
    );
    assert!(kiosk.marker().exists());
    assert!(
        kiosk
            .calls()
            .contains("systemctl enable --now kioskctl-browser.service"),
        "{}",
        kiosk.calls()
    );
    assert_eq!(kiosk.rules(), None);
    assert_eq!(
        status(&agent).await["touchpad_suppression"]["state"],
        "not_applied"
    );
}
