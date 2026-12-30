//! Runtime tests for the Management API and UI over TLS (#11, ADR-0003).
//!
//! Each test starts the real `kioskctl serve` with a test config and a TLS pair
//! made by the installer's own `openssl req` command, then talks to it over the
//! network: HTTPS from a LAN address, plain HTTP from a LAN address, and plain
//! HTTP over loopback as the kiosk Browser does.
//!
//! The Operator-supplied pair (#12) is configured in `admin.tls`; those tests
//! always leave a valid generated pair in the TLS directory as well, so an
//! Agent that fell back to it would be caught.

use std::{
    io::{BufRead, BufReader, Read, Write},
    net::{IpAddr, TcpListener, TcpStream, UdpSocket},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex, OnceLock, mpsc},
    time::{Duration, Instant},
};

use sha2::{Digest, Sha256};

const TOKEN: &str = "test-admin-token-4f9c";
const START_TIMEOUT: Duration = Duration::from_secs(30);

/// Run the installer's command (install.sh) to make a self-signed pair.
fn generate_pair(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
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

/// Two independent installer-made pairs, generated once per test run.
fn pairs() -> (&'static Path, &'static Path) {
    static PAIRS: OnceLock<(PathBuf, PathBuf)> = OnceLock::new();
    let (a, b) = PAIRS.get_or_init(|| {
        let tmp = Path::new(env!("CARGO_TARGET_TMPDIR"));
        // Pairs left by earlier runs (the static is never dropped), but not
        // those of a run that is still going.
        for old in std::fs::read_dir(tmp).into_iter().flatten().flatten() {
            let name = old.file_name().to_string_lossy().into_owned();
            if let Some(pid) = name.strip_prefix("management-tls-") {
                if !Path::new("/proc").join(pid).exists() {
                    let _ = std::fs::remove_dir_all(old.path());
                }
            }
        }
        let root = tmp.join(format!("management-tls-{}", std::process::id()));
        let (a, b) = (root.join("a"), root.join("b"));
        let ta = a.clone();
        let first = std::thread::spawn(move || generate_pair(&ta));
        generate_pair(&b);
        first.join().unwrap();
        (a, b)
    });
    (a, b)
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
    stderr: Arc<Mutex<String>>,
    _dir: tempfile::TempDir,
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// `admin.tls` settings for the test config.
fn operator_tls(cert: &Path, key: &Path) -> String {
    format!(
        "  tls:\n    certificate: {}\n    key: {}\n",
        yaml_path(cert),
        yaml_path(key)
    )
}

/// A path as a single-quoted YAML scalar.
fn yaml_path(p: &Path) -> String {
    format!(
        "'{}'",
        p.to_str().expect("UTF-8 test path").replace('\'', "''")
    )
}

fn spawn_agent(tls_dir: &Path, admin_tls: &str) -> (Child, u16, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let port = free_port();
    let plugins = dir.path().join("plugins.d");
    std::fs::create_dir(&plugins).unwrap();
    let config = dir.path().join("config.yaml");
    std::fs::write(
        &config,
        format!(
            "admin:\n  host: 0.0.0.0\n  port: {port}\n  auth:\n    enabled: true\n    token: {TOKEN}\n{admin_tls}plugins:\n  directory: {}\n",
            plugins.display()
        ),
    )
    .unwrap();
    let child = Command::new(env!("CARGO_BIN_EXE_kioskctl"))
        .arg("--config")
        .arg(&config)
        .arg("serve")
        .env("KIOSKCTL_TLS_DIR", tls_dir)
        .env_remove("RUST_LOG")
        // `GET /` serves web/index.html from the working directory when the
        // installed copy is absent.
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    (child, port, dir)
}

/// Start the Agent and wait until it reports that it is listening. The port
/// comes from the kernel and is free a moment before the Agent binds it; if
/// something takes it in between, try another one.
fn start_agent(tls_dir: &Path) -> Agent {
    start_agent_with(tls_dir, "")
}

fn start_agent_with(tls_dir: &Path, admin_tls: &str) -> Agent {
    for _ in 0..2 {
        match try_start_agent(tls_dir, admin_tls) {
            Ok(agent) => return agent,
            Err(stderr) if stderr.contains("Error: bind ") => continue,
            Err(stderr) => panic!("Agent did not start listening; stderr:\n{stderr}"),
        }
    }
    try_start_agent(tls_dir, admin_tls)
        .unwrap_or_else(|stderr| panic!("Agent did not start listening; stderr:\n{stderr}"))
}

fn try_start_agent(tls_dir: &Path, admin_tls: &str) -> Result<Agent, String> {
    let (mut child, port, dir) = spawn_agent(tls_dir, admin_tls);
    let stderr = Arc::new(Mutex::new(String::new()));
    let (tx, rx) = mpsc::channel();
    let pipe = child.stderr.take().unwrap();
    let log = stderr.clone();
    std::thread::spawn(move || {
        for line in BufReader::new(pipe).lines().map_while(Result::ok) {
            if line.contains("listening on") {
                let _ = tx.send(());
            }
            log.lock().unwrap().push_str(&(line + "\n"));
        }
    });
    let deadline = Instant::now() + START_TIMEOUT;
    loop {
        if rx.recv_timeout(Duration::from_millis(50)).is_ok() {
            return Ok(Agent {
                child,
                port,
                stderr,
                _dir: dir,
            });
        }
        let exited = child.try_wait().unwrap().is_some();
        if exited || Instant::now() > deadline {
            let _ = child.kill();
            let _ = child.wait();
            // Let the reader thread drain what the Agent wrote.
            std::thread::sleep(Duration::from_millis(100));
            return Err(stderr.lock().unwrap().clone());
        }
    }
}

/// Run the Agent with TLS material it must refuse; return its stderr.
fn start_must_fail(tls_dir: &Path) -> String {
    start_must_fail_with(tls_dir, "")
}

/// As `start_must_fail`, with `admin.tls` settings in the config.
fn start_must_fail_with(tls_dir: &Path, admin_tls: &str) -> String {
    let (mut child, _port, _dir) = spawn_agent(tls_dir, admin_tls);
    let deadline = Instant::now() + START_TIMEOUT;
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if Instant::now() > deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("Agent kept running with invalid TLS material in {tls_dir:?}");
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    let mut stderr = String::new();
    child
        .stderr
        .take()
        .unwrap()
        .read_to_string(&mut stderr)
        .unwrap();
    assert!(!status.success(), "Agent exited 0; stderr:\n{stderr}");
    assert!(
        !stderr.contains("listening on"),
        "Agent reported listening; stderr:\n{stderr}"
    );
    stderr
}

fn https_client() -> reqwest::Client {
    // The Operator pins the self-signed certificate by fingerprint instead of
    // trusting a CA; the tests check the fingerprint themselves.
    reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .tls_info(true)
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap()
}

fn plain_client() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap()
}

fn openssl_fingerprint(cert: &Path) -> String {
    let out = Command::new("openssl")
        .args(["x509", "-noout", "-fingerprint", "-sha256", "-in"])
        .arg(cert)
        .output()
        .unwrap();
    assert!(out.status.success());
    String::from_utf8(out.stdout)
        .unwrap()
        .trim()
        .split_once('=')
        .expect("openssl fingerprint output")
        .1
        .to_owned()
}

fn colon_hex(bytes: &[u8]) -> String {
    bytes
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":")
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
async fn https_with_a_valid_token_succeeds_and_without_one_is_rejected() {
    let (pair, _) = pairs();
    let agent = start_agent(pair);
    let base = format!("https://{}:{}", lan_ip(), agent.port);
    let client = https_client();

    let ok = client
        .get(format!("{base}/api/plugins"))
        .header("X-API-Key", TOKEN)
        .send()
        .await
        .unwrap();
    assert_eq!(ok.status(), 200);
    // The certificate presented is the installer's, with the fingerprint that
    // openssl (and so the installer) prints and the Agent logs.
    let der = ok
        .extensions()
        .get::<reqwest::tls::TlsInfo>()
        .and_then(|t| t.peer_certificate())
        .expect("peer certificate")
        .to_vec();
    let body: serde_json::Value = ok.json().await.unwrap();
    assert!(body["plugins"].is_array(), "{body}");
    let expected = openssl_fingerprint(&pair.join("server.crt"));
    assert_eq!(colon_hex(&Sha256::digest(&der)), expected);
    assert!(
        agent
            .stderr
            .lock()
            .unwrap()
            .contains(&format!("certificate SHA-256 fingerprint {expected}")),
        "fingerprint not logged:\n{}",
        agent.stderr.lock().unwrap()
    );

    let missing = client
        .get(format!("{base}/api/plugins"))
        .send()
        .await
        .unwrap();
    assert_eq!(missing.status(), 401);
    let wrong = client
        .post(format!("{base}/api/kiosk/enable"))
        .header("X-API-Key", "not-the-token")
        .send()
        .await
        .unwrap();
    assert_eq!(wrong.status(), 401);

    // The UI is served over HTTPS too.
    let ui = client.get(format!("{base}/")).send().await.unwrap();
    assert_eq!(ui.status(), 200);
    assert!(ui.text().await.unwrap().contains("<html"));
}

#[tokio::test(flavor = "multi_thread")]
async fn plain_http_from_the_lan_is_not_served() {
    let (pair, _) = pairs();
    let agent = start_agent(pair);
    let lan = lan_ip();

    for request in [
        "GET /api/health HTTP/1.1\r\nHost: kiosk\r\n\r\n".to_owned(),
        "GET / HTTP/1.1\r\nHost: kiosk\r\n\r\n".to_owned(),
        format!("GET /api/plugins HTTP/1.1\r\nHost: kiosk\r\nX-API-Key: {TOKEN}\r\n\r\n"),
    ] {
        let got = raw_plain_http(lan, agent.port, &request);
        assert!(
            got.is_empty(),
            "plain HTTP from {lan} got a response to {request:?}: {:?}",
            String::from_utf8_lossy(&got)
        );
    }
    let err = plain_client()
        .get(format!("http://{lan}:{}/api/health", agent.port))
        .send()
        .await;
    assert!(err.is_err(), "plain HTTP from the LAN was served: {err:?}");

    // Refusing those connections does not stop the Agent serving HTTPS, and
    // neither does a client that connects and sends nothing.
    let _silent = TcpStream::connect((lan, agent.port)).unwrap();
    let ok = https_client()
        .get(format!("https://{lan}:{}/api/health", agent.port))
        .send()
        .await
        .unwrap();
    assert_eq!(ok.status(), 200);
}

#[tokio::test(flavor = "multi_thread")]
async fn the_kiosk_browser_loads_the_ui_over_plain_loopback() {
    let (pair, _) = pairs();
    let agent = start_agent(pair);
    let base = format!("http://127.0.0.1:{}", agent.port);
    let client = plain_client();

    let ui = client.get(format!("{base}/")).send().await.unwrap();
    assert_eq!(ui.status(), 200);
    let index =
        std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("web/index.html"))
            .unwrap();
    assert_eq!(ui.text().await.unwrap(), index);
    let script = client
        .get(format!("{base}/static/app.js"))
        .send()
        .await
        .unwrap();
    assert_eq!(script.status(), 200);

    // Loopback skips TLS, not the Admin Token.
    let missing = client
        .get(format!("{base}/api/plugins"))
        .send()
        .await
        .unwrap();
    assert_eq!(missing.status(), 401);
    let ok = client
        .get(format!("{base}/api/plugins"))
        .header("X-API-Key", TOKEN)
        .send()
        .await
        .unwrap();
    assert_eq!(ok.status(), 200);

    // HTTPS works on loopback as well.
    let tls = https_client()
        .get(format!("https://127.0.0.1:{}/api/health", agent.port))
        .send()
        .await
        .unwrap();
    assert_eq!(tls.status(), 200);
}

fn assert_clear_error(stderr: &str, path: &Path, what: &str) {
    assert!(
        stderr.contains(&path.display().to_string()) && stderr.contains(what),
        "error does not name {path:?} and say {what:?}:\n{stderr}"
    );
    assert!(
        stderr.contains("HTTPS only"),
        "error does not say the Agent never falls back to HTTP:\n{stderr}"
    );
}

#[test]
fn startup_fails_with_a_clear_error_when_the_tls_pair_is_missing() {
    let (pair, _) = pairs();
    let dir = tempfile::tempdir().unwrap();

    let stderr = start_must_fail(dir.path());
    assert_clear_error(&stderr, &dir.path().join("server.crt"), "cannot be read");

    std::fs::copy(pair.join("server.crt"), dir.path().join("server.crt")).unwrap();
    let stderr = start_must_fail(dir.path());
    assert_clear_error(&stderr, &dir.path().join("server.key"), "cannot be read");

    std::fs::remove_file(dir.path().join("server.crt")).unwrap();
    std::fs::copy(pair.join("server.key"), dir.path().join("server.key")).unwrap();
    let stderr = start_must_fail(dir.path());
    assert_clear_error(&stderr, &dir.path().join("server.crt"), "cannot be read");
}

#[test]
fn startup_fails_with_a_clear_error_when_the_tls_pair_is_invalid() {
    let (pair, other) = pairs();
    let cert = std::fs::read(pair.join("server.crt")).unwrap();
    let key = std::fs::read(pair.join("server.key")).unwrap();
    let with = |crt: &[u8], k: &[u8]| {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("server.crt"), crt).unwrap();
        std::fs::write(dir.path().join("server.key"), k).unwrap();
        dir
    };

    let dir = with(b"", &key);
    let stderr = start_must_fail(dir.path());
    assert_clear_error(
        &stderr,
        &dir.path().join("server.crt"),
        "contains no PEM certificate",
    );

    let dir = with(b"not a certificate\n", &key);
    let stderr = start_must_fail(dir.path());
    assert_clear_error(
        &stderr,
        &dir.path().join("server.crt"),
        "contains no PEM certificate",
    );

    // Well-formed PEM whose contents are not a certificate.
    let dir = with(
        b"-----BEGIN CERTIFICATE-----\nAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n-----END CERTIFICATE-----\n",
        &key,
    );
    let stderr = start_must_fail(dir.path());
    assert_clear_error(
        &stderr,
        &dir.path().join("server.crt"),
        "cannot be used together",
    );

    let dir = with(&cert, b"not a key\n");
    let stderr = start_must_fail(dir.path());
    assert_clear_error(
        &stderr,
        &dir.path().join("server.key"),
        "no usable PEM private key",
    );

    // The certificate as the key.
    let dir = with(&cert, &cert);
    let stderr = start_must_fail(dir.path());
    assert_clear_error(
        &stderr,
        &dir.path().join("server.key"),
        "no usable PEM private key",
    );

    // A key from another pair.
    let other_key = std::fs::read(other.join("server.key")).unwrap();
    let dir = with(&cert, &other_key);
    let stderr = start_must_fail(dir.path());
    assert_clear_error(
        &stderr,
        &dir.path().join("server.key"),
        "cannot be used together",
    );
}

/// The DER of the first certificate in a PEM file, as the server presents it.
fn first_cert_der(pem: &Path) -> Vec<u8> {
    let out = Command::new("openssl")
        .args(["x509", "-outform", "DER", "-in"])
        .arg(pem)
        .output()
        .unwrap();
    assert!(out.status.success());
    out.stdout
}

fn served_cert(response: &reqwest::Response) -> Vec<u8> {
    response
        .extensions()
        .get::<reqwest::tls::TlsInfo>()
        .and_then(|t| t.peer_certificate())
        .expect("peer certificate")
        .to_vec()
}

fn openssl(dir: &Path, args: &[&str]) {
    let out = Command::new("openssl")
        .args(args)
        .current_dir(dir)
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "openssl {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
}

/// An Operator's own CA: a root, an intermediate, and an ECDSA server
/// certificate for this host's LAN address. Returns (root.crt, chain.pem,
/// server.key) with chain.pem = server certificate + intermediate, the usual
/// "full chain" file.
fn operator_ca(dir: &Path, ip: IpAddr) -> (PathBuf, PathBuf, PathBuf) {
    let ca_ext = "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n";
    std::fs::write(dir.join("ca.ext"), ca_ext).unwrap();
    std::fs::write(
        dir.join("server.ext"),
        format!(
            "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:{ip},DNS:kiosk.test\n"
        ),
    )
    .unwrap();
    openssl(
        dir,
        &[
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-keyout",
            "root.key",
            "-out",
            "root.crt",
            "-days",
            "2",
            "-subj",
            "/CN=Test Operator Root CA",
            "-addext",
            "basicConstraints=critical,CA:TRUE",
            "-addext",
            "keyUsage=critical,keyCertSign,cRLSign",
        ],
    );
    openssl(
        dir,
        &[
            "req",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-keyout",
            "int.key",
            "-out",
            "int.csr",
            "-subj",
            "/CN=Test Operator Intermediate CA",
        ],
    );
    openssl(
        dir,
        &[
            "x509",
            "-req",
            "-in",
            "int.csr",
            "-CA",
            "root.crt",
            "-CAkey",
            "root.key",
            "-set_serial",
            "2",
            "-days",
            "2",
            "-extfile",
            "ca.ext",
            "-out",
            "int.crt",
        ],
    );
    openssl(
        dir,
        &[
            "req",
            "-newkey",
            "ec",
            "-pkeyopt",
            "ec_paramgen_curve:prime256v1",
            "-nodes",
            "-keyout",
            "kiosk.key",
            "-out",
            "kiosk.csr",
            "-subj",
            "/CN=kiosk.test",
        ],
    );
    openssl(
        dir,
        &[
            "x509",
            "-req",
            "-in",
            "kiosk.csr",
            "-CA",
            "int.crt",
            "-CAkey",
            "int.key",
            "-set_serial",
            "3",
            "-days",
            "2",
            "-extfile",
            "server.ext",
            "-out",
            "kiosk.crt",
        ],
    );
    let mut chain = std::fs::read(dir.join("kiosk.crt")).unwrap();
    chain.extend(std::fs::read(dir.join("int.crt")).unwrap());
    std::fs::write(dir.join("fullchain.pem"), chain).unwrap();
    (
        dir.join("root.crt"),
        dir.join("fullchain.pem"),
        dir.join("kiosk.key"),
    )
}

#[tokio::test(flavor = "multi_thread")]
async fn a_configured_pair_is_served_instead_of_the_generated_one() {
    let (generated, operator) = pairs();
    // The Operator's files, under their own names and outside the TLS directory.
    let own = tempfile::tempdir().unwrap();
    let (cert, key) = (
        own.path().join("kiosk.example.pem"),
        own.path().join("kiosk.example.key"),
    );
    std::fs::copy(operator.join("server.crt"), &cert).unwrap();
    std::fs::copy(operator.join("server.key"), &key).unwrap();
    let agent = start_agent_with(generated, &operator_tls(&cert, &key));
    let base = format!("https://{}:{}", lan_ip(), agent.port);
    let client = https_client();

    let ok = client
        .get(format!("{base}/api/plugins"))
        .header("X-API-Key", TOKEN)
        .send()
        .await
        .unwrap();
    assert_eq!(ok.status(), 200);
    let served = served_cert(&ok);
    assert_eq!(
        served,
        first_cert_der(&cert),
        "not the configured certificate"
    );
    assert_ne!(served, first_cert_der(&generated.join("server.crt")));
    let expected = openssl_fingerprint(&cert);
    assert_eq!(colon_hex(&Sha256::digest(&served)), expected);
    let log = agent.stderr.lock().unwrap().clone();
    assert!(
        log.contains(&format!(
            "certificate SHA-256 fingerprint {expected} ({})",
            cert.display()
        )),
        "configured certificate and fingerprint not logged:\n{log}"
    );

    // The Admin Token is still required.
    let missing = client
        .get(format!("{base}/api/plugins"))
        .send()
        .await
        .unwrap();
    assert_eq!(missing.status(), 401);
    // Loopback plain HTTP for the kiosk Browser is unchanged.
    let ui = plain_client()
        .get(format!("http://127.0.0.1:{}/", agent.port))
        .send()
        .await
        .unwrap();
    assert_eq!(ui.status(), 200);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_certificate_from_the_operators_ca_verifies_with_only_that_ca_trusted() {
    let (generated, _) = pairs();
    let ip = lan_ip();
    let ca = tempfile::tempdir().unwrap();
    let (root, chain, key) = operator_ca(ca.path(), ip);
    let agent = start_agent_with(generated, &operator_tls(&chain, &key));

    // A client that trusts the Operator's root CA and nothing else, with full
    // certificate and hostname verification. It needs the intermediate, so
    // this also checks that the whole chain file is served.
    let root = reqwest::Certificate::from_pem(&std::fs::read(&root).unwrap()).unwrap();
    let verifying = reqwest::Client::builder()
        .tls_built_in_root_certs(false)
        .add_root_certificate(root)
        .tls_info(true)
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap();
    let ok = verifying
        .get(format!("https://{ip}:{}/api/plugins", agent.port))
        .header("X-API-Key", TOKEN)
        .send()
        .await
        .unwrap();
    assert_eq!(ok.status(), 200);
    assert_eq!(served_cert(&ok), first_cert_der(&chain));

    // The same client refuses the generated self-signed pair.
    let generated_agent = start_agent(generated);
    let refused = verifying
        .get(format!("https://{ip}:{}/api/health", generated_agent.port))
        .send()
        .await;
    assert!(
        refused.is_err(),
        "self-signed pair was trusted: {refused:?}"
    );
}

/// The error names the configured file and setting, says what is wrong, and
/// says that the Agent neither serves HTTP nor uses the generated pair.
fn assert_configured_error(stderr: &str, path: &Path, setting: &str, what: &str) {
    assert!(
        stderr.contains(&format!("{} ({setting})", path.display())) && stderr.contains(what),
        "error does not name {path:?} ({setting}) and say {what:?}:\n{stderr}"
    );
    assert!(
        stderr.contains("HTTPS only")
            && stderr.contains("does not fall back to the generated self-signed pair"),
        "error does not say the Agent falls back to neither HTTP nor the generated pair:\n{stderr}"
    );
}

#[test]
fn startup_fails_without_fallback_when_the_configured_pair_is_unreadable() {
    let (generated, operator) = pairs();
    let (cert, key) = (operator.join("server.crt"), operator.join("server.key"));
    let dir = tempfile::tempdir().unwrap();
    let absent = dir.path().join("absent.pem");
    let a_dir = dir.path().join("a-directory");
    std::fs::create_dir(&a_dir).unwrap();

    for bad in [&absent, &a_dir] {
        let stderr = start_must_fail_with(generated, &operator_tls(bad, &key));
        assert_configured_error(&stderr, bad, "admin.tls.certificate", "cannot be read");
        let stderr = start_must_fail_with(generated, &operator_tls(&cert, bad));
        assert_configured_error(&stderr, bad, "admin.tls.key", "cannot be read");
    }
}

#[test]
fn startup_fails_without_fallback_when_the_configured_pair_is_mismatched() {
    let (generated, operator) = pairs();
    let cert = operator.join("server.crt");
    // The generated pair's key: valid, but not the configured certificate's.
    let other_key = generated.join("server.key");
    let stderr = start_must_fail_with(generated, &operator_tls(&cert, &other_key));
    assert_configured_error(
        &stderr,
        &cert,
        "admin.tls.certificate",
        "cannot be used together",
    );
    assert!(
        stderr.contains(&format!("{} (admin.tls.key)", other_key.display())),
        "{stderr}"
    );

    // An ECDSA certificate from a CA with an RSA key.
    let ca = tempfile::tempdir().unwrap();
    let (_, chain, _) = operator_ca(ca.path(), lan_ip());
    let stderr = start_must_fail_with(
        generated,
        &operator_tls(&chain, &operator.join("server.key")),
    );
    assert_configured_error(
        &stderr,
        &chain,
        "admin.tls.certificate",
        "cannot be used together",
    );

    // The files swapped, and a file that is not a certificate.
    let key = operator.join("server.key");
    let stderr = start_must_fail_with(generated, &operator_tls(&key, &cert));
    assert_configured_error(
        &stderr,
        &key,
        "admin.tls.certificate",
        "contains no PEM certificate",
    );
    let junk = ca.path().join("junk.pem");
    std::fs::write(&junk, "not a certificate\n").unwrap();
    let stderr = start_must_fail_with(generated, &operator_tls(&cert, &junk));
    assert_configured_error(&stderr, &junk, "admin.tls.key", "no usable PEM private key");
}

#[test]
fn startup_fails_when_admin_tls_names_only_half_a_pair_or_a_relative_path() {
    let (generated, operator) = pairs();
    let cert = operator.join("server.crt");
    for (admin_tls, says) in [
        (
            format!("  tls:\n    certificate: {}\n", yaml_path(&cert)),
            "admin.tls.certificate is set but admin.tls.key is empty",
        ),
        (
            format!(
                "  tls:\n    key: {}\n",
                yaml_path(&operator.join("server.key"))
            ),
            "admin.tls.key is set but admin.tls.certificate is empty",
        ),
        (
            operator_tls(Path::new("server.crt"), &operator.join("server.key")),
            "admin.tls.certificate must be an absolute path",
        ),
    ] {
        let stderr = start_must_fail_with(generated, &admin_tls);
        assert!(stderr.contains(says), "expected {says:?}:\n{stderr}");
    }
}
