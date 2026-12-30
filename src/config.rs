use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

/// Schema history: 12 is the plain-HTTP 0.6 schema; 13 adds `admin.tls`
/// (#12) and marks a config migrated for the HTTPS-only Agent (#13).
pub const CONFIG_VERSION: u64 = 13;

pub fn default_config() -> Value {
    json!({
      "version": CONFIG_VERSION, "device":{"name":"kiosk"},
      "browser":{"url":"https://example.com","provider":"auto","executable":"auto","user_data_dir":"auto","incognito":false,"devtools_port":9222,"extra_args":[],"pages":[],"zoom":1.0,"color_scheme":"auto","touch_ui":{"pull_to_refresh":true,"pull_threshold_px":110,"edge_drawer":false,"onscreen_keyboard":false},"prompts":{"password_manager":false,"notifications":"block","translate":false,"autofill":false}},
      "launcher":{"command":"","args":[],"working_directory":"","environment":{}},
      "admin":{"host":"0.0.0.0","port":2324,"auth":{"enabled":true,"token":"CHANGE_ME"},"tls":{"certificate":"","key":""}},
      "system":{"kiosk_user":"kiosk","session_service":"kioskctl-browser.service","tty":"tty1","runtime_dir":"auto","wayland_display":"auto","allow_power_actions":true,"enabled_marker":"/etc/kioskctl/kiosk.enabled"},
      "display":{"output":"auto","mode":"preferred","refresh_hz":"auto","scale":1.0,"transform":"normal","settle_timeout":12.0,"settle_delay":1.0,"reinitialize_on_start":true,"brightness_backend":"auto"},
      "input":{"rotate_touch_with_display":true,"ignore_touch_mouse_emulation":true,"disable_touchpad_in_kiosk":false},
      "audio":{"provider":"auto"},"temperature":{"primary":"auto"},
      "monitoring":{"thresholds":{"cpu_percent":90,"memory_percent":90,"disk_percent":90,"temperature_c":80}},
      "idle":{"enabled":false,"dim_after_seconds":300,"off_after_seconds":600,"dim_brightness":20,"wake_on_input":true},
      "screensaver":{"enabled":false,"after_seconds":120,"interval_seconds":10,"fit":"contain","shuffle":false,"background":"#000000","keep_display_on":true,"image_dir":"/var/lib/kioskctl/screensaver"},
      "mqtt":{"enabled":false,"host":"127.0.0.1","port":1883,"username":"","password":"","base_topic":"kioskctl"},
      "plugins":{"directory":"/etc/kioskctl/plugins.d","homeassistant":{"enabled":false,"discovery_prefix":"homeassistant"},"digital_signage":{"installed":false,"enabled":false,"after_seconds":120,"interval_seconds":10,"fit":"cover","shuffle":false,"background":"#000000","keep_display_on":true,"schedule_enabled":false,"schedule_start":"00:00","schedule_end":"23:59","schedule_days":[0,1,2,3,4,5,6],"asset_dir":"/var/lib/kioskctl/plugins/digital-signage/assets"},"immich":{"installed":false,"enabled":false,"server_url":"","api_key":"","album_id":"","after_seconds":120,"interval_seconds":15,"fit":"contain","background":"#000000","keep_display_on":true,"random_count":100,"cache_seconds":300}},
      "update":{"command":""}
    })
}

fn merge(base: &mut Value, overlay: Value) {
    match (base, overlay) {
        (Value::Object(a), Value::Object(b)) => {
            for (k, v) in b {
                merge(a.entry(k).or_insert(Value::Null), v);
            }
        }
        (a, b) => *a = b,
    }
}

/// The effective config: `raw` brought to [`CONFIG_VERSION`], merged over the
/// defaults and validated.
pub fn migrate(raw: Value) -> Result<Value> {
    let raw = upgrade(raw)?;
    let mut out = default_config();
    merge(&mut out, raw);
    validate(&out)?;
    Ok(out)
}

/// `raw` brought to [`CONFIG_VERSION`] as written: old keys are moved and new
/// ones added, but settings it leaves out stay out, so their defaults keep
/// applying. Not validated; see [`migrate`].
fn upgrade(mut raw: Value) -> Result<Value> {
    let version = raw.get("version").and_then(Value::as_u64).unwrap_or(1);
    if version > CONFIG_VERSION {
        bail!("config version {version} is newer than supported version {CONFIG_VERSION}")
    }
    if version <= 3 {
        let mqtt = raw.get_mut("mqtt").and_then(Value::as_object_mut);
        let (enabled, prefix) = mqtt
            .map(|m| {
                (
                    m.remove("home_assistant_discovery"),
                    m.remove("discovery_prefix"),
                )
            })
            .unwrap_or((None, None));
        let root = raw
            .as_object_mut()
            .context("config root must be a mapping")?;
        let plugins = root
            .entry("plugins")
            .or_insert_with(|| json!({}))
            .as_object_mut()
            .context("plugins must be a mapping")?;
        let ha = plugins
            .entry("homeassistant")
            .or_insert_with(|| json!({}))
            .as_object_mut()
            .context("homeassistant must be a mapping")?;
        if let Some(v) = enabled {
            ha.insert("enabled".into(), v);
        }
        if let Some(v) = prefix {
            ha.insert("discovery_prefix".into(), v);
        }
    }
    if version <= 12 {
        // 12 -> 13, plain HTTP -> HTTPS only (#13): `admin.host`, `admin.port`
        // and the Admin Token keep their values. An empty `admin.tls` is
        // written out, so the file shows that the generated pair is served.
        if let Some(admin) = raw.get_mut("admin").and_then(Value::as_object_mut) {
            admin
                .entry("tls")
                .or_insert_with(|| json!({"certificate": "", "key": ""}));
        }
    }
    // Any schema: the 0.6 Management UI saved the input settings under
    // `display` (#14). They belong in `input`; a value under `display` can
    // only come from a UI save, so it is the newer choice and wins.
    if let Some(display) = raw.get_mut("display").and_then(Value::as_object_mut) {
        let moved: Vec<(&str, Value)> = crate::input::KEYS
            .iter()
            .filter_map(|k| display.remove(*k).map(|v| (*k, v)))
            .collect();
        if !moved.is_empty() {
            let input = raw
                .as_object_mut()
                .context("config root must be a mapping")?
                .entry("input")
                .or_insert_with(|| json!({}))
                .as_object_mut()
                .context("input must be a mapping")?;
            for (k, v) in moved {
                input.insert(k.to_owned(), v);
            }
        }
    }
    raw["version"] = json!(CONFIG_VERSION);
    Ok(raw)
}

pub fn validate(c: &Value) -> Result<()> {
    for (path, v) in [
        ("admin.port", c.pointer("/admin/port")),
        ("browser.devtools_port", c.pointer("/browser/devtools_port")),
        ("mqtt.port", c.pointer("/mqtt/port")),
    ] {
        let p = v
            .and_then(Value::as_u64)
            .with_context(|| format!("{path} must be an integer"))?;
        if !(1..=65535).contains(&p) {
            bail!("{path} must be between 1 and 65535")
        }
    }
    let zoom = c
        .pointer("/browser/zoom")
        .and_then(Value::as_f64)
        .unwrap_or(1.0);
    if !(0.5..=2.0).contains(&zoom) {
        bail!("browser.zoom must be between 0.5 and 2.0")
    }
    let fit = c
        .pointer("/screensaver/fit")
        .and_then(Value::as_str)
        .unwrap_or("contain");
    if !["contain", "cover"].contains(&fit) {
        bail!("screensaver.fit must be contain or cover")
    }
    let bg = c
        .pointer("/screensaver/background")
        .and_then(Value::as_str)
        .unwrap_or("");
    if bg.len() != 7 || !bg.starts_with('#') || !bg[1..].chars().all(|x| x.is_ascii_hexdigit()) {
        bail!("screensaver.background must be #RRGGBB")
    }
    let transform = c
        .pointer("/display/transform")
        .and_then(Value::as_str)
        .unwrap_or("normal");
    if !["normal", "90", "180", "270"].contains(&transform) {
        bail!("display.transform must be normal, 90, 180, or 270")
    }
    let command = c
        .pointer("/launcher/command")
        .and_then(Value::as_str)
        .unwrap_or("");
    if !command.is_empty() && !Path::new(command).is_absolute() {
        bail!("launcher.command must be an absolute path, or empty to use Chromium")
    }
    for key in crate::input::KEYS {
        if let Some(v) = c.pointer(&format!("/input/{key}")) {
            if !v.is_boolean() {
                bail!("input.{key} must be true or false")
            }
        }
    }
    operator_tls_pair(c)?;
    if !c
        .pointer("/launcher/args")
        .map(Value::is_array)
        .unwrap_or(true)
    {
        bail!("launcher.args must be a list")
    }
    if !c
        .pointer("/launcher/environment")
        .map(Value::is_object)
        .unwrap_or(true)
    {
        bail!("launcher.environment must be a mapping")
    }
    Ok(())
}

/// The certificate and key the Operator configured in `admin.tls`, or `None`
/// when both are empty and the Agent uses the installer's generated pair.
/// Setting only one of the two, a non-string value or a relative path is an
/// error: the Agent never guesses the other half of a pair.
pub fn operator_tls_pair(c: &Value) -> Result<Option<(PathBuf, PathBuf)>> {
    let path_at = |key: &str| -> Result<String> {
        match c.pointer(&format!("/admin/tls/{key}")) {
            None | Some(Value::Null) => Ok(String::new()),
            Some(Value::String(s)) => Ok(s.clone()),
            Some(_) => {
                bail!("admin.tls.{key} must be a file path, or empty to use the generated pair")
            }
        }
    };
    if !c
        .pointer("/admin/tls")
        .map(|v| v.is_object() || v.is_null())
        .unwrap_or(true)
    {
        bail!("admin.tls must be a mapping with certificate and key")
    }
    let (cert, key) = (path_at("certificate")?, path_at("key")?);
    match (cert.is_empty(), key.is_empty()) {
        (true, true) => return Ok(None),
        (false, true) => bail!(
            "admin.tls.certificate is set but admin.tls.key is empty. Set both to use your own certificate and key, or leave both empty to use the generated pair"
        ),
        (true, false) => bail!(
            "admin.tls.key is set but admin.tls.certificate is empty. Set both to use your own certificate and key, or leave both empty to use the generated pair"
        ),
        (false, false) => {}
    }
    for (name, p) in [("certificate", &cert), ("key", &key)] {
        if !Path::new(p).is_absolute() {
            bail!("admin.tls.{name} must be an absolute path (got {p:?})")
        }
    }
    Ok(Some((PathBuf::from(cert), PathBuf::from(key))))
}

pub fn load(path: &Path) -> Result<Value> {
    if !path.exists() {
        return Ok(default_config());
    };
    let text = fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
    migrate(serde_yaml::from_str(&text).context("parse YAML")?)
}

/// The schema of a config file before and after [`migrate_file`].
#[derive(Debug, PartialEq, Eq)]
pub enum FileMigration {
    /// The file was already at [`CONFIG_VERSION`] and was not written.
    Current,
    /// The file was migrated from this schema and saved.
    Migrated { from: u64 },
}

/// Bring the config file at `path` to [`CONFIG_VERSION`] and write it back
/// in place (atomically, keeping its owner and mode). Only the migration is
/// written: settings the file leaves out are not filled in with defaults.
/// A file that is already current is not written. A file that does not
/// exist, cannot be parsed, is newer than this release or whose effective
/// config fails validation is an error and stays as it is.
pub fn migrate_file(path: &Path) -> Result<FileMigration> {
    let text = fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
    let raw: Value = serde_yaml::from_str(&text).context("parse YAML")?;
    let from = raw.get("version").and_then(Value::as_u64).unwrap_or(1);
    migrate(raw.clone())?;
    if from == CONFIG_VERSION {
        return Ok(FileMigration::Current);
    }
    write_atomic(path, &upgrade(raw)?)?;
    Ok(FileMigration::Migrated { from })
}

/// Save the effective config: `c` migrated, merged over the defaults and
/// validated. Returns what was saved.
pub fn save(path: &Path, c: &Value) -> Result<Value> {
    let effective = migrate(c.clone())?;
    write_atomic(path, &effective)?;
    Ok(effective)
}

fn write_atomic(path: &Path, valid: &Value) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?
    };
    let tmp = PathBuf::from(format!("{}.tmp", path.display()));
    let previous = fs::metadata(path).ok();
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)?;
    file.write_all(serde_yaml::to_string(valid)?.as_bytes())?;
    file.sync_all()?;
    if let Some(meta) = previous {
        fs::set_permissions(&tmp, fs::Permissions::from_mode(meta.mode() & 0o777))?;
        unsafe {
            libc_chown(&tmp, meta.uid(), meta.gid())?;
        }
    }
    fs::rename(tmp, path)?;
    Ok(())
}

unsafe fn libc_chown(path: &Path, uid: u32, gid: u32) -> Result<()> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let p = CString::new(path.as_os_str().as_bytes())?;
    if unsafe { libc::chown(p.as_ptr(), uid, gid) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}

pub fn redacted(c: &Value) -> Value {
    let mut x = c.clone();
    for p in [
        "/admin/auth/token",
        "/mqtt/password",
        "/plugins/immich/api_key",
    ] {
        if let Some(v) = x.pointer_mut(p) {
            let set = v.as_str().map(|s| !s.is_empty()).unwrap_or(false);
            *v = json!(if set { "***" } else { "" });
        }
    }
    x
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn migrates_old() {
        let x = migrate(json!({"version":3,"mqtt":{"home_assistant_discovery":true}})).unwrap();
        assert_eq!(x["version"], 13);
        assert_eq!(
            x.pointer("/plugins/homeassistant/enabled"),
            Some(&json!(true))
        );
    }
    #[test]
    fn rejects_future() {
        assert!(migrate(json!({"version":99})).is_err());
    }
    #[test]
    fn the_generated_tls_pair_is_the_default() {
        assert_eq!(operator_tls_pair(&default_config()).unwrap(), None);
        let old = migrate(json!({"admin":{"port":2324}})).unwrap();
        assert_eq!(old.pointer("/admin/tls/certificate"), Some(&json!("")));
        assert_eq!(operator_tls_pair(&old).unwrap(), None);
    }
    #[test]
    fn an_operator_tls_pair_is_read_from_admin_tls() {
        let c = migrate(json!({"admin":{"tls":{"certificate":"/etc/ssl/kiosk.pem","key":"/etc/ssl/kiosk.key"}}})).unwrap();
        assert_eq!(
            operator_tls_pair(&c).unwrap(),
            Some(("/etc/ssl/kiosk.pem".into(), "/etc/ssl/kiosk.key".into()))
        );
    }
    #[test]
    fn rejects_half_relative_or_non_string_tls_settings() {
        for (tls, says) in [
            (json!({"certificate":"/a.pem"}), "admin.tls.key is empty"),
            (json!({"key":"/a.key"}), "admin.tls.certificate is empty"),
            (
                json!({"certificate":"a.pem","key":"/a.key"}),
                "admin.tls.certificate must be an absolute path",
            ),
            (
                json!({"certificate":"/a.pem","key":"a.key"}),
                "admin.tls.key must be an absolute path",
            ),
            (
                json!({"certificate":7,"key":"/a.key"}),
                "admin.tls.certificate must be a file path",
            ),
            (json!("/a.pem"), "admin.tls must be a mapping"),
        ] {
            let err = migrate(json!({"admin":{"tls":tls}}))
                .unwrap_err()
                .to_string();
            assert!(err.contains(says), "{tls}: {err}");
        }
    }
    #[test]
    fn input_settings_the_0_6_ui_saved_under_display_move_to_input() {
        let x = migrate(json!({
            "version": 13,
            "display": {"transform": "90", "ignore_touch_mouse_emulation": false, "disable_touchpad_in_kiosk": true},
            "input": {"ignore_touch_mouse_emulation": true, "rotate_touch_with_display": false},
        }))
        .unwrap();
        assert_eq!(x.pointer("/display/ignore_touch_mouse_emulation"), None);
        assert_eq!(x.pointer("/display/disable_touchpad_in_kiosk"), None);
        assert_eq!(x.pointer("/display/transform"), Some(&json!("90")));
        assert_eq!(
            x["input"],
            json!({"ignore_touch_mouse_emulation": false, "disable_touchpad_in_kiosk": true, "rotate_touch_with_display": false})
        );
        assert!(
            migrate(json!({"input": {"disable_touchpad_in_kiosk": "yes"}}))
                .unwrap_err()
                .to_string()
                .contains("input.disable_touchpad_in_kiosk must be true or false")
        );
    }
    #[test]
    fn rejects_relative_launcher() {
        assert!(migrate(json!({"launcher":{"command":"my-app"}})).is_err());
    }
}
