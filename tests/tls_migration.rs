//! Migrating a plain-HTTP install to TLS (#13, ADR-0003).
//!
//! The fixture is the config of a plain-HTTP 0.6.20 install (schema 12, no
//! `admin.tls`). These tests run the real `kioskctl migrate-config` on a copy
//! of it, check the migrated file with `kioskctl check-config`, then start the
//! real `kioskctl serve` with it and call the Management API over HTTPS from a
//! LAN address, on the configured port, with the Admin Token the install
//! already had.
//!
//! The installer side (certificate generated if needed, migrate before the
//! Agent restarts, the config backup and the rollback flow) is covered by
//! `tests/test_tls_migration_harness.sh`.

use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{IpAddr, TcpListener, TcpStream, UdpSocket},
    path::{Path, PathBuf},
    process::{Child, Command, Output, Stdio},
    sync::mpsc,
    time::{Duration, Instant},
};

const FIXTURE: &str = include_str!("tls-migration-fixtures/config-0.6.20-http.yaml");
/// The values the Operator set in the fixture.
const LEGACY_TOKEN: &str = "legacy-http-token-5e1b9a";
const LEGACY_PORT_LINE: &str = "  port: 8443\n";
const LEGACY_PLUGINS_LINE: &str = "  directory: /etc/kioskctl/plugins.d\n";
const START_TIMEOUT: Duration = Duration::from_secs(30);

fn kioskctl(config: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_kioskctl"))
        .arg("--config")
        .arg(config)
        .args(args)
        .env_remove("RUST_LOG")
        .output()
        .unwrap()
}

fn text(out: &[u8]) -> String {
    String::from_utf8_lossy(out).into_owned()
}

fn yaml(path: &Path) -> serde_yaml::Value {
    serde_yaml::from_str(&fs::read_to_string(path).unwrap()).unwrap()
}

fn at<'a>(v: &'a serde_yaml::Value, path: &[&str]) -> &'a serde_yaml::Value {
    path.iter().fold(v, |v, k| &v[*k])
}

/// Every leaf of `before` has the same value in `after`, except `version`.
fn assert_kept(before: &serde_yaml::Value, after: &serde_yaml::Value, path: &str) {
    match before {
        serde_yaml::Value::Mapping(m) => {
            for (k, v) in m {
                let k = k.as_str().expect("string keys");
                if path.is_empty() && k == "version" {
                    continue;
                }
                assert_kept(v, &after[k], &format!("{path}.{k}"));
            }
        }
        _ => assert_eq!(after, before, "{path} changed"),
    }
}

/// A copy of the legacy fixture in its own directory. `port` replaces the
/// Operator's 8443, so parallel tests do not collide; the plugin directory
/// moves into the temp dir so nothing on the host is read.
struct Legacy {
    dir: tempfile::TempDir,
    config: PathBuf,
}

fn legacy_config(port: Option<u16>) -> Legacy {
    let dir = tempfile::tempdir().unwrap();
    let plugins = dir.path().join("plugins.d");
    fs::create_dir(&plugins).unwrap();
    let mut text = FIXTURE.to_owned();
    assert_eq!(text.matches(LEGACY_PLUGINS_LINE).count(), 1);
    text = text.replace(
        LEGACY_PLUGINS_LINE,
        &format!("  directory: {}\n", plugins.display()),
    );
    if let Some(port) = port {
        assert_eq!(text.matches(LEGACY_PORT_LINE).count(), 1);
        text = text.replace(LEGACY_PORT_LINE, &format!("  port: {port}\n"));
    }
    let config = dir.path().join("config.yaml");
    fs::write(&config, text).unwrap();
    Legacy { dir, config }
}

#[test]
fn migrate_config_brings_a_plain_http_config_to_the_current_schema_and_keeps_the_admin_token() {
    let legacy = legacy_config(None);
    let before = yaml(&legacy.config);
    assert_eq!(at(&before, &["version"]).as_u64(), Some(12));
    assert!(at(&before, &["admin", "tls"]).is_null());

    let out = kioskctl(&legacy.config, &["migrate-config"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    let said = text(&out.stdout);
    assert!(
        said.contains(&format!(
            "Migrated {} from schema 12 to schema 13",
            legacy.config.display()
        )),
        "{said}"
    );

    let after = yaml(&legacy.config);
    assert_eq!(at(&after, &["version"]).as_u64(), Some(13));
    assert_eq!(
        at(&after, &["admin", "auth", "token"]).as_str(),
        Some(LEGACY_TOKEN)
    );
    assert_eq!(
        at(&after, &["admin", "auth", "enabled"]).as_bool(),
        Some(true)
    );
    assert_eq!(at(&after, &["admin", "host"]).as_str(), Some("0.0.0.0"));
    assert_eq!(at(&after, &["admin", "port"]).as_u64(), Some(8443));
    // The generated pair stays in use: both settings empty.
    assert_eq!(
        at(&after, &["admin", "tls", "certificate"]).as_str(),
        Some("")
    );
    assert_eq!(at(&after, &["admin", "tls", "key"]).as_str(), Some(""));
    // Every value the legacy file set is kept (only `version` changes), and
    // settings it left out stay out, so later default changes still apply.
    assert_eq!(
        at(&after, &["device", "name"]).as_str(),
        Some("Lobby Kiosk")
    );
    assert_kept(&before, &after, "");
    let mut added = after.clone();
    added["admin"]
        .as_mapping_mut()
        .unwrap()
        .remove("tls")
        .expect("admin.tls written");
    assert_kept(&added, &before, "");

    let check = kioskctl(&legacy.config, &["check-config"]);
    assert!(check.status.success(), "{}", text(&check.stderr));
    assert_eq!(text(&check.stdout), "configuration is valid (schema 13)\n");

    // A second run finds nothing to do and leaves the file byte for byte.
    let migrated = fs::read(&legacy.config).unwrap();
    let again = kioskctl(&legacy.config, &["migrate-config"]);
    assert!(again.status.success(), "{}", text(&again.stderr));
    assert!(
        text(&again.stdout).contains("is already at schema 13; it was not changed"),
        "{}",
        text(&again.stdout)
    );
    assert_eq!(fs::read(&legacy.config).unwrap(), migrated);
}

/// Run the installer's command (install.sh) to make a self-signed pair.
fn generate_pair(dir: &Path) {
    fs::create_dir_all(dir).unwrap();
    let status = Command::new("openssl")
        .args(["req", "-x509", "-newkey", "rsa:4096", "-keyout"])
        .arg(dir.join("server.key"))
        .arg("-out")
        .arg(dir.join("server.crt"))
        .args(["-days", "365", "-nodes", "-subj", "/CN=kioskctl"])
        .stderr(Stdio::null())
        .status()
        .expect("these tests need the openssl command, as the installer does");
    assert!(status.success(), "openssl req failed");
}

fn openssl_fingerprint(cert: &Path) -> String {
    let out = Command::new("openssl")
        .args(["x509", "-noout", "-fingerprint", "-sha256", "-in"])
        .arg(cert)
        .output()
        .unwrap();
    assert!(out.status.success());
    text(&out.stdout)
        .trim()
        .split_once('=')
        .expect("openssl fingerprint output")
        .1
        .to_owned()
}

/// A non-loopback address of this host. Connecting to it from here gives the
/// Agent a LAN peer address, like an Operator's machine.
fn lan_ip() -> IpAddr {
    let s = UdpSocket::bind("0.0.0.0:0").unwrap();
    // No packet is sent; this only selects the outgoing interface.
    s.connect("192.0.2.1:9")
        .expect("these tests need a non-loopback IPv4 interface");
    let ip = s.local_addr().unwrap().ip();
    assert!(
        !ip.is_loopback() && !ip.is_unspecified(),
        "no non-loopback IPv4 address found (got {ip}); the LAN tests cannot run"
    );
    ip
}

fn free_port() -> u16 {
    TcpListener::bind("0.0.0.0:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

struct Agent {
    child: Child,
    port: u16,
    stderr: String,
    _legacy: Legacy,
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Migrate a fresh copy of the legacy fixture (on a free port), give it a
/// generated pair, and start the Agent with it. The port comes from the
/// kernel and is free a moment before the Agent binds it; if something takes
/// it in between, start over on another one.
fn start_migrated_agent() -> Agent {
    for attempt in 0..3 {
        let port = free_port();
        let legacy = legacy_config(Some(port));
        let out = kioskctl(&legacy.config, &["migrate-config"]);
        assert!(out.status.success(), "{}", text(&out.stderr));
        let tls = legacy.dir.path().join("tls");
        generate_pair(&tls);
        let mut child = Command::new(env!("CARGO_BIN_EXE_kioskctl"))
            .arg("--config")
            .arg(&legacy.config)
            .arg("serve")
            .env("KIOSKCTL_TLS_DIR", &tls)
            .env_remove("RUST_LOG")
            .current_dir(env!("CARGO_MANIFEST_DIR"))
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let (tx, rx) = mpsc::channel();
        let pipe = child.stderr.take().unwrap();
        std::thread::spawn(move || {
            // Keep reading after the startup line, so the Agent never blocks
            // on a full pipe.
            for line in BufReader::new(pipe).lines().map_while(Result::ok) {
                let _ = tx.send(line);
            }
        });
        let deadline = Instant::now() + START_TIMEOUT;
        let mut stderr = String::new();
        loop {
            match rx.recv_timeout(Duration::from_millis(50)) {
                Ok(line) => {
                    stderr.push_str(&line);
                    stderr.push('\n');
                    if line.contains("listening on") {
                        return Agent {
                            child,
                            port,
                            stderr,
                            _legacy: legacy,
                        };
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) if Instant::now() < deadline => {}
                Err(_) => break,
            }
        }
        let _ = child.kill();
        let _ = child.wait();
        if !(stderr.contains("Error: bind ") && attempt < 2) {
            panic!("Agent did not start listening; stderr:\n{stderr}");
        }
    }
    unreachable!()
}

fn https_client() -> reqwest::Client {
    // The Operator pins the self-signed certificate by fingerprint instead of
    // trusting a CA; the test checks the fingerprint itself.
    reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .tls_info(true)
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap()
}

/// Send a raw plain-HTTP request and return whatever comes back before the
/// connection closes (or after 5 s of silence).
fn raw_plain_http(ip: IpAddr, port: u16, request: &str) -> Vec<u8> {
    let mut s = TcpStream::connect((ip, port)).unwrap();
    s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    // A refused connection may already be closed when the request is written.
    let _ = s.write_all(request.as_bytes());
    let mut got = Vec::new();
    let _ = s.read_to_end(&mut got);
    got
}

#[tokio::test(flavor = "multi_thread")]
async fn a_migrated_plain_http_install_serves_https_on_its_port_with_the_same_admin_token() {
    let agent = start_migrated_agent();
    let port = agent.port;
    assert!(
        agent
            .stderr
            .contains(&format!("listening on https://0.0.0.0:{port} ")),
        "{}",
        agent.stderr
    );
    let lan = lan_ip();
    let base = format!("https://{lan}:{port}");
    let client = https_client();

    // The Operator's existing Admin Token works over HTTPS.
    let ok = client
        .get(format!("{base}/api/plugins"))
        .header("X-API-Key", LEGACY_TOKEN)
        .send()
        .await
        .unwrap();
    assert_eq!(ok.status(), 200);
    let der = ok
        .extensions()
        .get::<reqwest::tls::TlsInfo>()
        .and_then(|t| t.peer_certificate())
        .expect("peer certificate")
        .to_vec();
    let served = sha2_fingerprint(&der);
    let pair = agent._legacy.dir.path().join("tls/server.crt");
    assert_eq!(served, openssl_fingerprint(&pair));
    assert!(
        agent
            .stderr
            .contains(&format!("certificate SHA-256 fingerprint {served}")),
        "{}",
        agent.stderr
    );

    // TLS adds to the token; it does not replace it.
    for token in [None, Some("CHANGE_ME"), Some("not-the-token")] {
        let mut req = client.get(format!("{base}/api/plugins"));
        if let Some(token) = token {
            req = req.header("X-API-Key", token);
        }
        assert_eq!(req.send().await.unwrap().status(), 401, "{token:?}");
    }

    // The old plain-HTTP URL from the LAN gets no response at all.
    let request = format!(
        "GET /api/plugins HTTP/1.1\r\nHost: kiosk\r\nConnection: close\r\nX-API-Key: {LEGACY_TOKEN}\r\n\r\n"
    );
    let got = raw_plain_http(lan, port, &request);
    assert!(got.is_empty(), "{:?}", String::from_utf8_lossy(&got));

    // The kiosk Browser keeps using plain HTTP over loopback, token unchanged.
    let got = raw_plain_http("127.0.0.1".parse().unwrap(), port, &request);
    assert!(
        String::from_utf8_lossy(&got).starts_with("HTTP/1.1 200"),
        "{:?}",
        String::from_utf8_lossy(&got)
    );
}

fn sha2_fingerprint(der: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(der)
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":")
}

#[test]
fn migrate_config_leaves_a_config_it_cannot_migrate_unchanged() {
    for (what, from, to, says) in [
        (
            "an invalid value",
            LEGACY_PORT_LINE,
            "  port: 70000\n",
            "admin.port must be between 1 and 65535",
        ),
        (
            "a newer schema",
            "version: 12\n",
            "version: 14\n",
            "config version 14 is newer than supported version 13",
        ),
        (
            "half an Operator TLS pair",
            "    token: legacy-http-token-5e1b9a\n",
            "    token: legacy-http-token-5e1b9a\n  tls:\n    certificate: /etc/ssl/kiosk.pem\n",
            "admin.tls.certificate is set but admin.tls.key is empty",
        ),
    ] {
        let legacy = legacy_config(None);
        let original = fs::read_to_string(&legacy.config).unwrap();
        assert_eq!(original.matches(from).count(), 1, "{what}");
        fs::write(&legacy.config, original.replace(from, to)).unwrap();
        let before = fs::read(&legacy.config).unwrap();
        let out = kioskctl(&legacy.config, &["migrate-config"]);
        assert!(!out.status.success(), "{what}: migrate-config exited 0");
        assert!(
            text(&out.stderr).contains(says),
            "{what}: {}",
            text(&out.stderr)
        );
        assert_eq!(
            fs::read(&legacy.config).unwrap(),
            before,
            "{what}: file changed"
        );
        let left: Vec<_> = fs::read_dir(legacy.dir.path())
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        assert_eq!(left.len(), 2, "{what}: stray files {left:?}");
    }

    // A missing config is an error, not a newly written default.
    let dir = tempfile::tempdir().unwrap();
    let missing = dir.path().join("config.yaml");
    let out = kioskctl(&missing, &["migrate-config"]);
    assert!(!out.status.success());
    assert!(
        text(&out.stderr).contains(&format!("read {}", missing.display())),
        "{}",
        text(&out.stderr)
    );
    assert!(!missing.exists());
}

#[test]
fn migrate_config_does_not_rewrite_a_config_already_at_the_current_schema() {
    // The shipped config is current and has comments; rewriting it would
    // drop them.
    let dir = tempfile::tempdir().unwrap();
    let config = dir.path().join("config.yaml");
    let shipped =
        fs::read(Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/config.yaml")).unwrap();
    fs::write(&config, &shipped).unwrap();
    let out = kioskctl(&config, &["migrate-config"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(
        text(&out.stdout),
        format!(
            "{} is already at schema 13; it was not changed\n",
            config.display()
        )
    );
    assert_eq!(fs::read(&config).unwrap(), shipped);
}
