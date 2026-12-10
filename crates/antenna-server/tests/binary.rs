// SPDX-License-Identifier: AGPL-3.0-only
//! The `antenna-server` binary: it starts on loopback with both roles, serves the mailbox API over TLS 1.3 with
//! `X25519MLKEM768` only and a self-signed certificate whose pin it prints and keeps (D-148), and refuses any address
//! beyond loopback and any proof-of-work difficulty below the specification.

use std::io::{BufRead, BufReader};
use std::net::SocketAddr;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use antenna_proto::mailbox::{MbxServer, Pin};
use http_body_util::Empty;
use hyper::Request;
use hyper::body::Bytes;
use hyper_util::rt::TokioIo;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::aws_lc_rs::{self, kx_group};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use tokio_rustls::TlsConnector;

const BIN: &str = env!("CARGO_BIN_EXE_antenna-server");

/// Kills the child by PID when the test ends, however it ends.
struct Child(std::process::Child);

impl Drop for Child {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// The server's certificate passes when its SubjectPublicKeyInfo hashes to the pin the binary printed, and the
/// handshake is signed by that key: the check the daemon makes for a self-signed server (D-148).
#[derive(Debug)]
struct PinCheck(Pin);

impl ServerCertVerifier for PinCheck {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if antenna_server::tls::spki_pin(end_entity).expect("parse") == self.0 {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General("pin".into()))
        }
    }

    fn verify_tls12_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            m,
            c,
            d,
            &aws_lc_rs::default_provider().signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            m,
            c,
            d,
            &aws_lc_rs::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        aws_lc_rs::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// A TLS client with these versions and groups that checks the pin.
fn client(
    pin: Pin,
    versions: &[&'static rustls::SupportedProtocolVersion],
    groups: Vec<&'static dyn rustls::crypto::SupportedKxGroup>,
) -> TlsConnector {
    let mut p = aws_lc_rs::default_provider();
    p.kx_groups = groups;
    let cfg = rustls::ClientConfig::builder_with_provider(Arc::new(p))
        .with_protocol_versions(versions)
        .expect("versions")
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(PinCheck(pin)))
        .with_no_client_auth();
    TlsConnector::from(Arc::new(cfg))
}

async fn handshake(
    addr: SocketAddr,
    c: &TlsConnector,
) -> std::io::Result<tokio_rustls::client::TlsStream<tokio::net::TcpStream>> {
    let tcp = tokio::net::TcpStream::connect(addr).await?;
    c.connect(ServerName::try_from("localhost").expect("name"), tcp)
        .await
}

/// `GET /mbx/v1/info` over an established TLS stream: the status.
async fn info_over(stream: tokio_rustls::client::TlsStream<tokio::net::TcpStream>) -> u16 {
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .expect("http handshake");
    tokio::spawn(conn);
    let req = Request::builder()
        .uri("/mbx/v1/info")
        .header("host", "localhost")
        .body(Empty::<Bytes>::new())
        .expect("request");
    send.send_request(req)
        .await
        .expect("response")
        .status()
        .as_u16()
}

struct Ready {
    addr: SocketAddr,
    pin: Pin,
    value: serde_json::Value,
    _child: Child,
}

async fn start_binary(data: &std::path::Path) -> Ready {
    let mut child = Child(
        Command::new(BIN)
            .args(["--relay", "127.0.0.1:0", "--data-dir"])
            .arg(data)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn"),
    );
    let stdout = child.0.stdout.take().expect("stdout");
    let line = tokio::task::spawn_blocking(move || {
        let mut line = String::new();
        BufReader::new(stdout).read_line(&mut line).map(|_| line)
    });
    let line = tokio::time::timeout(Duration::from_secs(20), line)
        .await
        .expect("ready line in time")
        .expect("join")
        .expect("read");
    let value: serde_json::Value = serde_json::from_str(line.trim()).expect("JSON ready line");
    let mailbox = value["mailbox"].as_str().expect("mailbox URL").to_string();
    assert!(mailbox.starts_with("https://127.0.0.1:"), "{mailbox}");
    let server = MbxServer::from_spec(value["server"].as_str().expect("server")).expect("spec");
    assert_eq!(server.url, mailbox);
    let pins = server.pin.expect("a self-signed server prints its pin");
    assert_eq!(
        value["pin"].as_str(),
        Some(data_encoding::BASE64.encode(&pins[0].0).as_str())
    );
    let addr = mailbox
        .trim_start_matches("https://")
        .trim_end_matches('/')
        .parse()
        .expect("addr");
    Ready {
        addr,
        pin: pins[0],
        value,
        _child: child,
    }
}

#[tokio::test]
async fn the_binary_serves_both_roles_on_loopback_over_tls_with_a_stable_pin() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let data = tmp.path().join("data");
    let r = start_binary(&data).await;
    let relay = r.value["relay"].as_str().expect("relay URL");
    assert!(relay.starts_with("http://127.0.0.1:"), "{relay}");

    // TLS 1.3 with X25519MLKEM768, the printed pin, and the API answers
    let ok = client(
        r.pin,
        &[&rustls::version::TLS13],
        vec![kx_group::X25519MLKEM768],
    );
    let stream = handshake(r.addr, &ok).await.expect("TLS 1.3 handshake");
    let (_, conn) = stream.get_ref();
    assert_eq!(
        conn.protocol_version(),
        Some(rustls::ProtocolVersion::TLSv1_3)
    );
    assert_eq!(
        conn.negotiated_key_exchange_group().map(|g| g.name()),
        Some(rustls::NamedGroup::X25519MLKEM768)
    );
    assert_eq!(info_over(stream).await, 200);

    // The same data directory gives the same pin after a restart
    let pin = r.pin;
    drop(r);
    let again = start_binary(&data).await;
    assert_eq!(again.pin, pin, "the pin survives a restart");
    drop(again);
}

#[tokio::test]
async fn the_binary_refuses_plain_http_tls_1_2_and_a_classical_group() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let r = start_binary(&tmp.path().join("data")).await;

    // A client that offers only X25519 gets a handshake failure, not a classical fallback (MAILBOX §3, §8.1)
    let classical = client(r.pin, &[&rustls::version::TLS13], vec![kx_group::X25519]);
    let e = handshake(r.addr, &classical).await.expect_err("refused");
    assert!(e.to_string().contains("HandshakeFailure"), "{e}");
    // TLS 1.2 is not offered at all, whatever the group
    let tls12 = client(
        r.pin,
        &[&rustls::version::TLS12],
        vec![
            kx_group::X25519MLKEM768,
            kx_group::X25519,
            kx_group::SECP256R1,
        ],
    );
    let e = handshake(r.addr, &tls12).await.expect_err("refused");
    assert!(e.to_string().contains("ProtocolVersion"), "{e}");
    // Plain HTTP gets no answer from the API
    let plain = tokio::time::timeout(Duration::from_secs(15), call_plain(r.addr))
        .await
        .expect("in time");
    assert!(plain.is_none(), "plain HTTP must not be served");
}

/// A plain HTTP `GET info`: `None` when the server does not answer it.
async fn call_plain(addr: SocketAddr) -> Option<u16> {
    let stream = tokio::net::TcpStream::connect(addr).await.ok()?;
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .ok()?;
    tokio::spawn(conn);
    let req = Request::builder()
        .uri("/mbx/v1/info")
        .header("host", addr.to_string())
        .body(Empty::<Bytes>::new())
        .ok()?;
    Some(send.send_request(req).await.ok()?.status().as_u16())
}

#[test]
fn the_binary_refuses_a_public_address_and_a_cheaper_proof_of_work() {
    for args in [
        vec!["--listen", "0.0.0.0:0"],
        vec!["--relay", "0.0.0.0:0"],
        vec!["--pow-bits", "17"],
    ] {
        let out = Command::new(BIN).args(&args).output().expect("run");
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(out.stdout.is_empty(), "no ready line for {args:?}");
    }
}

#[test]
fn the_binary_refuses_acme_it_cannot_run() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let data = tmp.path().join("data");
    let data = data.to_str().expect("utf-8 path");
    let cert = tmp.path().join("c.pem");
    let cert = cert.to_str().expect("utf-8 path");
    for args in [
        // no data directory to cache the account and the certificate
        vec!["--acme-domain", "mbx.example.com"],
        // a certificate and ACME at once
        vec![
            "--data-dir",
            data,
            "--acme-domain",
            "mbx.example.com",
            "--tls-cert",
            cert,
            "--tls-key",
            cert,
        ],
        // names TLS-ALPN-01 cannot prove
        vec!["--data-dir", data, "--acme-domain", "203.0.113.7"],
        vec!["--data-dir", data, "--acme-domain", "*.example.com"],
        // a directory that is not HTTPS; ACME options without a name
        vec![
            "--data-dir",
            data,
            "--acme-domain",
            "mbx.example.com",
            "--acme-directory",
            "http://127.0.0.1:9/dir",
        ],
        vec!["--data-dir", data, "--acme-contact", "ops@example.com"],
        // loopback only stays (D-143)
        vec![
            "--data-dir",
            data,
            "--acme-domain",
            "mbx.example.com",
            "--listen",
            "0.0.0.0:0",
        ],
    ] {
        let out = Command::new(BIN).args(&args).output().expect("run");
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(out.stdout.is_empty(), "no ready line for {args:?}");
    }
}

#[tokio::test]
async fn the_binary_with_acme_gives_its_public_name_without_a_pin() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let data = tmp.path().join("data");
    // The directory is a loopback port nothing answers on: the run never leaves the machine
    let mut child = Child(
        Command::new(BIN)
            .args([
                "--acme-domain",
                "Mbx.Example.com",
                "--acme-contact",
                "ops@example.com",
            ])
            .args(["--acme-directory", "https://127.0.0.1:9/dir", "--data-dir"])
            .arg(&data)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn"),
    );
    let stdout = child.0.stdout.take().expect("stdout");
    let line = tokio::task::spawn_blocking(move || {
        let mut line = String::new();
        BufReader::new(stdout).read_line(&mut line).map(|_| line)
    });
    let line = tokio::time::timeout(Duration::from_secs(20), line)
        .await
        .expect("ready line in time")
        .expect("join")
        .expect("read");
    let value: serde_json::Value = serde_json::from_str(line.trim()).expect("JSON ready line");
    assert_eq!(value["server"], "https://mbx.example.com/");
    assert!(value["pin"].is_null());
    assert!(
        value["mailbox"]
            .as_str()
            .is_some_and(|m| m.starts_with("https://127.0.0.1:"))
    );
    // No self-signed key is made in ACME mode; the ACME cache directory is
    assert!(!data.join(antenna_server::tls::KEY_FILE).exists());
    assert!(data.join(antenna_server::acme::CACHE_DIR).is_dir());
}

/// `--check` sees the server the way a node does (D-148): over TLS 1.3 with `X25519MLKEM768`, the certificate against
/// the printed pin, then `info` with the 30-day ceiling (D-160). Another key under the same name fails the check.
#[tokio::test]
async fn the_check_passes_with_the_pin_and_fails_with_another() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let r = start_binary(&tmp.path().join("data")).await;
    let spec = r.value["server"].as_str().expect("server").to_string();
    let report = antenna_server::check::check(&spec, None)
        .await
        .expect("the check passes");
    assert_eq!(report.verified_by, "pin");
    assert_eq!(report.info.limits.ttl_days, 30);
    assert_eq!(report.info.roles, ["mailbox", "quiet", "relay"]);

    // The command line prints the same and exits 0
    let out = tokio::task::spawn_blocking({
        let spec = spec.clone();
        move || Command::new(BIN).args(["--check", &spec]).output()
    })
    .await
    .expect("join")
    .expect("run");
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(out.status.success(), "{text} {:?}", out.stderr);
    assert!(
        text.contains("ok, TLS 1.3 with X25519MLKEM768, certificate checked by pin"),
        "{text}"
    );
    assert!(text.contains("blobs kept 30 days at most"), "{text}");

    // A pin of another key: refused before anything is sent
    let other = MbxServer {
        url: MbxServer::from_spec(&spec).expect("spec").url,
        pin: Some(vec![Pin([7; 32])]),
    };
    let e = antenna_server::check::check(&other.to_spec(), None)
        .await
        .expect_err("another pin fails");
    assert!(e.message.contains("TLS"), "{}", e.message);
    // No pin and no authority for a self-signed certificate: refused too
    let bare = MbxServer::from_spec(&spec).expect("spec").url;
    assert!(antenna_server::check::check(&bare, None).await.is_err());
}

/// The push role (D-163) starts only with its whole configuration and a key file only the server's user can read; a
/// refused start writes no ready line.
#[cfg(unix)]
#[test]
fn the_binary_refuses_a_push_role_it_cannot_run() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().expect("tempdir");
    let data = tmp.path().join("data");
    let data = data.to_str().expect("utf-8 path");
    let key = tmp.path().join("AuthKey.p8");
    std::fs::write(
        &key,
        "-----BEGIN PRIVATE KEY-----\nAA==\n-----END PRIVATE KEY-----\n",
    )
    .expect("key");
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o644)).expect("chmod");
    let key = key.to_str().expect("utf-8 path");
    let ids = [
        "--apns-key-id",
        "ABCDE12345",
        "--apns-team-id",
        "TEAM123456",
    ];
    let with = |extra: &[&'static str]| {
        let mut a = vec!["--data-dir", data, "--push-app", "com.example.app"];
        a.extend_from_slice(extra);
        a
    };
    let mut cases = vec![
        // no key
        with(&ids),
        // no key id and team id
        with(&["--apns-key-file"]),
    ];
    cases[1].push(key);
    let mut readable = with(&ids);
    readable.extend(["--apns-key-file", key]);
    cases.push(readable.clone());
    // the key ID is ten characters
    let mut short = vec![
        "--data-dir",
        data,
        "--push-app",
        "com.example.app",
        "--apns-key-file",
        key,
    ];
    short.extend(["--apns-key-id", "ABC", "--apns-team-id", "TEAM123456"]);
    cases.push(short);
    for args in &cases {
        let out = Command::new(BIN).args(args).output().expect("run");
        assert_eq!(out.status.code(), Some(2), "{args:?}: {out:?}");
        assert!(out.stdout.is_empty(), "no ready line for {args:?}");
    }
    let out = Command::new(BIN).args(&readable).output().expect("run");
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("owner-only"),
        "{out:?}"
    );
}
