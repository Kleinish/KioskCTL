//! HTTPS for the Management API and UI (ADR-0003).
//!
//! The Agent listens on one port. A connection that opens with a TLS handshake
//! is served over HTTPS. Any other connection is served as plain HTTP only when
//! it comes from a loopback address, so the kiosk Browser can load the UI at
//! `http://127.0.0.1:<port>`. Plain HTTP from any other address is closed
//! without a response. Token authentication is the same on every connection.

use anyhow::{Context, Result, anyhow, bail};
use sha2::{Digest, Sha256};
use std::{
    io,
    net::{IpAddr, SocketAddr},
    path::Path,
    pin::Pin,
    sync::Arc,
    task::{Context as TaskContext, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::{TcpListener, TcpStream},
    sync::{Semaphore, mpsc},
};
use tokio_rustls::{
    TlsAcceptor,
    rustls::{
        ServerConfig,
        crypto::ring,
        pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject},
    },
    server::TlsStream,
};

/// The first byte of every TLS record that opens a handshake.
const TLS_HANDSHAKE: u8 = 0x16;
/// A client must send its first bytes and finish the handshake within this time.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
/// At most this many connections wait for their first bytes or handshake at
/// once; further connections wait in the kernel's accept queue.
const MAX_PENDING_HANDSHAKES: usize = 128;

/// The certificate and key the Agent serves, checked and ready to use.
pub struct TlsMaterial {
    pub config: Arc<ServerConfig>,
    /// SHA-256 of the leaf certificate (DER), as `AB:CD:…`, the same form as
    /// `openssl x509 -noout -fingerprint -sha256`.
    pub fingerprint: String,
}

const NO_FALLBACK: &str = "The Agent serves the Management API over HTTPS only and does not start without a valid certificate and key";

/// Where the pair the Agent loads comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PairSource {
    /// The installer's self-signed pair (`server.crt`, `server.key`), used
    /// when `admin.tls` is empty.
    Generated,
    /// The Operator's own pair, from `admin.tls.certificate` and `admin.tls.key`.
    Configured,
}

impl PairSource {
    fn cert(self, path: &Path) -> String {
        match self {
            PairSource::Generated => format!("TLS certificate {}", path.display()),
            PairSource::Configured => {
                format!("TLS certificate {} (admin.tls.certificate)", path.display())
            }
        }
    }
    fn key(self, path: &Path) -> String {
        match self {
            PairSource::Generated => format!("TLS key {}", path.display()),
            PairSource::Configured => format!("TLS key {} (admin.tls.key)", path.display()),
        }
    }
    fn no_fallback(self) -> String {
        match self {
            PairSource::Generated => NO_FALLBACK.to_owned(),
            PairSource::Configured => {
                format!("{NO_FALLBACK}; it does not fall back to the generated self-signed pair")
            }
        }
    }
}

/// Read and check the certificate and key. Every failure names the file, the
/// setting it came from and what is wrong with it.
pub fn load(cert_path: &Path, key_path: &Path, source: PairSource) -> Result<TlsMaterial> {
    let (cert_name, key_name) = (source.cert(cert_path), source.key(key_path));
    let no_fallback = source.no_fallback();
    let cert_pem = std::fs::read(cert_path)
        .with_context(|| format!("{cert_name} cannot be read. {no_fallback}"))?;
    let key_pem = std::fs::read(key_path)
        .with_context(|| format!("{key_name} cannot be read. {no_fallback}"))?;
    let certs = CertificateDer::pem_slice_iter(&cert_pem)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| anyhow!("{cert_name} is not valid PEM: {e}. {no_fallback}"))?;
    if certs.is_empty() {
        bail!("{cert_name} contains no PEM certificate. {no_fallback}");
    }
    let key = PrivateKeyDer::from_pem_slice(&key_pem).map_err(|e| {
        anyhow!("{key_name} contains no usable PEM private key: {e}. {no_fallback}")
    })?;
    let fingerprint = fingerprint(&certs[0]);
    // ring is the provider reqwest already builds in; aws-lc-rs would add a
    // second crypto library. rustls deprecates ring only because it lacks
    // post-quantum key exchange.
    #[allow(deprecated)]
    let provider = ring::default_provider();
    let mut config = ServerConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .context("TLS protocol versions")?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| {
            anyhow!(
                "{cert_name} and {} cannot be used together: {e}. {no_fallback}",
                key_name.trim_start_matches("TLS ")
            )
        })?;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(TlsMaterial {
        config: Arc::new(config),
        fingerprint,
    })
}

fn fingerprint(cert: &CertificateDer<'_>) -> String {
    Sha256::digest(cert.as_ref())
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":")
}

/// Whether a connection that does not start a TLS handshake may be served as
/// plain HTTP. Only loopback peers may (`127.0.0.0/8`, `::1`, and IPv4-mapped
/// loopback on a dual-stack socket).
pub fn plain_http_allowed(peer: SocketAddr) -> bool {
    match peer.ip() {
        IpAddr::V4(ip) => ip.is_loopback(),
        IpAddr::V6(ip) => ip
            .to_ipv4_mapped()
            .map_or(ip.is_loopback(), |v4| v4.is_loopback()),
    }
}

/// A connection the Management API serves: HTTPS, or plain HTTP from loopback.
pub enum Connection {
    Tls(Box<TlsStream<TcpStream>>),
    LoopbackPlain(TcpStream),
}

impl AsyncRead for Connection {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Connection::Tls(s) => Pin::new(s.as_mut()).poll_read(cx, buf),
            Connection::LoopbackPlain(s) => Pin::new(s).poll_read(cx, buf),
        }
    }
}

impl AsyncWrite for Connection {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match self.get_mut() {
            Connection::Tls(s) => Pin::new(s.as_mut()).poll_write(cx, buf),
            Connection::LoopbackPlain(s) => Pin::new(s).poll_write(cx, buf),
        }
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Connection::Tls(s) => Pin::new(s.as_mut()).poll_flush(cx),
            Connection::LoopbackPlain(s) => Pin::new(s).poll_flush(cx),
        }
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        match self.get_mut() {
            Connection::Tls(s) => Pin::new(s.as_mut()).poll_shutdown(cx),
            Connection::LoopbackPlain(s) => Pin::new(s).poll_shutdown(cx),
        }
    }
}

/// An `axum::serve` listener that yields only connections the Agent may serve.
/// Each TCP connection is classified (and its TLS handshake done) in its own
/// task, so a slow or silent client cannot hold up other connections.
pub struct ManagementListener {
    local_addr: SocketAddr,
    ready: mpsc::Receiver<(Connection, SocketAddr)>,
}

impl ManagementListener {
    pub fn new(tcp: TcpListener, tls: Arc<ServerConfig>) -> io::Result<Self> {
        let local_addr = tcp.local_addr()?;
        let (tx, ready) = mpsc::channel(64);
        let acceptor = TlsAcceptor::from(tls);
        let pending = Arc::new(Semaphore::new(MAX_PENDING_HANDSHAKES));
        tokio::spawn(async move {
            loop {
                let Ok(permit) = pending.clone().acquire_owned().await else {
                    return;
                };
                // Stop (and close the socket) once the listener is dropped.
                let (stream, peer) = tokio::select! {
                    _ = tx.closed() => return,
                    accepted = tcp.accept() => match accepted {
                        Ok(x) => x,
                        Err(e) => {
                            tracing::warn!("accept: {e}");
                            tokio::time::sleep(Duration::from_millis(50)).await;
                            continue;
                        }
                    },
                };
                let tx = tx.clone();
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    let slot = permit;
                    match tokio::time::timeout(HANDSHAKE_TIMEOUT, classify(stream, peer, acceptor))
                        .await
                    {
                        Ok(Some(conn)) => {
                            drop(slot);
                            let _ = tx.send((conn, peer)).await;
                        }
                        Ok(None) => {}
                        Err(_) => tracing::debug!("{peer}: no request or handshake in time"),
                    }
                });
            }
        });
        Ok(Self { local_addr, ready })
    }
}

async fn classify(stream: TcpStream, peer: SocketAddr, tls: TlsAcceptor) -> Option<Connection> {
    let mut first = [0u8; 1];
    match stream.peek(&mut first).await {
        Ok(1) => {}
        _ => return None,
    }
    if first[0] == TLS_HANDSHAKE {
        match tls.accept(stream).await {
            Ok(s) => Some(Connection::Tls(Box::new(s))),
            Err(e) => {
                tracing::debug!("{peer}: TLS handshake failed: {e}");
                None
            }
        }
    } else if plain_http_allowed(peer) {
        Some(Connection::LoopbackPlain(stream))
    } else {
        tracing::debug!("{peer}: refused plain HTTP; the Management API is served over HTTPS only");
        None
    }
}

impl axum::serve::Listener for ManagementListener {
    type Io = Connection;
    type Addr = SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        match self.ready.recv().await {
            Some(conn) => conn,
            // The accept task never ends while the listener exists.
            None => std::future::pending().await,
        }
    }

    fn local_addr(&self) -> io::Result<Self::Addr> {
        Ok(self.local_addr)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_loopback_peers_may_use_plain_http() {
        for allowed in [
            "127.0.0.1:1",
            "127.8.9.10:1",
            "[::1]:1",
            "[::ffff:127.0.0.1]:1",
        ] {
            assert!(plain_http_allowed(allowed.parse().unwrap()), "{allowed}");
        }
        for refused in [
            "192.168.1.20:1",
            "10.0.0.1:1",
            "0.0.0.0:1",
            "[::ffff:192.168.1.20]:1",
            "[fe80::1]:1",
            "[::]:1",
        ] {
            assert!(!plain_http_allowed(refused.parse().unwrap()), "{refused}");
        }
    }
}
