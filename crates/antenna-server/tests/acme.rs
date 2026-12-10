// SPDX-License-Identifier: AGPL-3.0-only
//! ACME on the mailbox API (D-149), without the internet: the directory is a loopback address nothing answers on, and
//! the certificate the authority would have issued is put into the server's cache beforehand, signed by a test
//! authority. What is checked is everything around the order: the cached certificate is served with TLS 1.3 and
//! `X25519MLKEM768` only, a TLS-ALPN-01 hello gets no certificate the server does not hold a challenge for, nothing is
//! served before a certificate exists, and the configurations ACME cannot work with are refused at start. The order
//! itself is the last test, against a local Pebble, `#[ignore]`d.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use antenna_server::{Config, Server, acme};
use http_body_util::Empty;
use hyper::Request;
use hyper::body::Bytes;
use hyper_util::rt::TokioIo;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::aws_lc_rs::{self, kx_group};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use tokio_rustls::TlsConnector;
use tokio_rustls_acme::CertCache;
use tokio_rustls_acme::caches::DirCache;

const NAME: &str = "mbx.example.com";
/// Loopback, port 9 (discard): nothing answers, so a renewal attempt fails fast and never leaves the machine.
const DIRECTORY: &str = "https://127.0.0.1:9/dir";

/// A test authority and the PEM the ACME cache holds for a certificate it signed: the key (PKCS#8) first, then the
/// chain, the layout `tokio-rustls-acme` writes after an order.
struct Ca {
    cert: CertificateDer<'static>,
    issuer: rcgen::Issuer<'static, rcgen::KeyPair>,
}

impl Ca {
    fn new() -> Self {
        let key = rcgen::KeyPair::generate().unwrap();
        let mut params = rcgen::CertificateParams::new(Vec::<String>::new()).unwrap();
        params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
        params
            .distinguished_name
            .push(rcgen::DnType::CommonName, "Antenna test authority");
        params.key_usages = vec![
            rcgen::KeyUsagePurpose::KeyCertSign,
            rcgen::KeyUsagePurpose::CrlSign,
        ];
        let cert = params.self_signed(&key).unwrap();
        Self {
            cert: cert.der().clone(),
            issuer: rcgen::Issuer::new(params, key),
        }
    }

    fn cache_pem(&self, name: &str) -> Vec<u8> {
        let key = rcgen::KeyPair::generate().unwrap();
        let cert = rcgen::CertificateParams::new(vec![name.to_string()])
            .unwrap()
            .signed_by(&key, &self.issuer)
            .unwrap();
        format!("{}\n{}", key.serialize_pem(), cert.pem()).into_bytes()
    }
}

/// Accepts any certificate: for checking that the server presents none at all.
#[derive(Debug)]
struct AnyCert;

impl ServerCertVerifier for AnyCert {
    fn verify_server_cert(
        &self,
        _: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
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

/// A TLS client with these versions, groups and ALPN; it trusts `root`, or any certificate without one.
fn client(
    root: Option<&CertificateDer<'static>>,
    versions: &[&'static rustls::SupportedProtocolVersion],
    groups: Vec<&'static dyn rustls::crypto::SupportedKxGroup>,
    alpn: &[&[u8]],
) -> TlsConnector {
    let mut p = aws_lc_rs::default_provider();
    p.kx_groups = groups;
    let builder = rustls::ClientConfig::builder_with_provider(Arc::new(p))
        .with_protocol_versions(versions)
        .unwrap();
    let mut cfg = match root {
        Some(root) => {
            let mut store = rustls::RootCertStore::empty();
            store.add(root.clone()).unwrap();
            builder.with_root_certificates(store).with_no_client_auth()
        }
        None => builder
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(AnyCert))
            .with_no_client_auth(),
    };
    cfg.alpn_protocols = alpn.iter().map(|a| a.to_vec()).collect();
    TlsConnector::from(Arc::new(cfg))
}

fn pq(root: Option<&CertificateDer<'static>>) -> TlsConnector {
    client(
        root,
        &[&rustls::version::TLS13],
        vec![kx_group::X25519MLKEM768],
        &[b"http/1.1"],
    )
}

async fn handshake(
    addr: SocketAddr,
    c: &TlsConnector,
) -> std::io::Result<tokio_rustls::client::TlsStream<tokio::net::TcpStream>> {
    let tcp = tokio::net::TcpStream::connect(addr).await?;
    c.connect(ServerName::try_from(NAME).unwrap(), tcp).await
}

/// `GET /mbx/v1/info` over an established TLS stream: the status.
async fn info_over(stream: tokio_rustls::client::TlsStream<tokio::net::TcpStream>) -> u16 {
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(stream))
        .await
        .unwrap();
    tokio::spawn(conn);
    let req = Request::builder()
        .uri("/mbx/v1/info")
        .header("host", NAME)
        .body(Empty::<Bytes>::new())
        .unwrap();
    send.send_request(req).await.unwrap().status().as_u16()
}

fn options() -> acme::Options {
    let mut o = acme::Options::new(vec![NAME.to_string()]);
    o.directory = DIRECTORY.to_string();
    o
}

async fn start(data: &Path) -> Server {
    Server::start(Config {
        data_dir: Some(data.to_path_buf()),
        acme: Some(options()),
        ..Config::default()
    })
    .await
    .unwrap()
}

/// Puts a certificate for [`NAME`] into the cache the way the crate stores one after an order.
async fn seed_cache(data: &Path, ca: &Ca) {
    DirCache::new(data.join(acme::CACHE_DIR))
        .store_cert(&[NAME.to_string()], DIRECTORY, &ca.cache_pem(NAME))
        .await
        .unwrap();
}

/// The cached certificate is deployed by the client's task shortly after start: wait for the first good handshake.
async fn first_handshake(
    addr: SocketAddr,
    c: &TlsConnector,
) -> tokio_rustls::client::TlsStream<tokio::net::TcpStream> {
    for _ in 0..100 {
        if let Ok(s) = handshake(addr, c).await {
            return s;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("the cached certificate was never served");
}

#[tokio::test]
async fn a_cached_acme_certificate_is_served_over_tls_1_3_with_the_post_quantum_group_only() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    let ca = Ca::new();
    antenna_server::private_dir(&data).unwrap();
    seed_cache(&data, &ca).await;
    let server = start(&data).await;
    let addr = server.addr();

    // A client that checks the name against the authority: TLS 1.3, X25519MLKEM768, and the API answers
    let stream = first_handshake(addr, &pq(Some(&ca.cert))).await;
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

    // A classical-only client and a TLS 1.2 client get no handshake: the ACME certificate does not loosen D-148
    let classical = client(
        Some(&ca.cert),
        &[&rustls::version::TLS13],
        vec![kx_group::X25519, kx_group::SECP256R1],
        &[b"http/1.1"],
    );
    assert!(
        handshake(addr, &classical).await.is_err(),
        "classical group"
    );
    let tls12 = client(
        Some(&ca.cert),
        &[&rustls::version::TLS12],
        aws_lc_rs::default_provider().kx_groups,
        &[b"http/1.1"],
    );
    assert!(handshake(addr, &tls12).await.is_err(), "TLS 1.2");

    // A TLS-ALPN-01 hello reaches the challenge configuration, which presents only a challenge certificate; the server
    // holds none for the name, so even a client that accepts any certificate gets nothing, classical or not
    for groups in [vec![kx_group::X25519], vec![kx_group::X25519MLKEM768]] {
        let challenge = client(
            None,
            &[&rustls::version::TLS13],
            groups,
            &[acme::ALPN_CHALLENGE],
        );
        assert!(handshake(addr, &challenge).await.is_err(), "acme-tls/1");
    }
    // A hello that offers acme-tls/1 beside http/1.1 is an ordinary client and still needs the post-quantum group
    let mixed = client(
        Some(&ca.cert),
        &[&rustls::version::TLS13],
        vec![kx_group::X25519],
        &[b"http/1.1", acme::ALPN_CHALLENGE],
    );
    assert!(
        handshake(addr, &mixed).await.is_err(),
        "mixed ALPN, classical"
    );

    // The ACME files stay in an owner-only directory
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(data.join(acme::CACHE_DIR))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o700);
    }
    server.shutdown().await;
}

#[tokio::test]
async fn before_the_first_certificate_nothing_is_served_and_nothing_falls_back() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    let server = start(&data).await;
    let addr = server.addr();
    // Give the client's task time to try the (unreachable) directory and fail
    tokio::time::sleep(Duration::from_millis(500)).await;
    // No self-signed stand-in: a client that would accept any certificate is offered none
    assert!(handshake(addr, &pq(None)).await.is_err());
    let challenge = client(
        None,
        &[&rustls::version::TLS13],
        vec![kx_group::X25519MLKEM768],
        &[acme::ALPN_CHALLENGE],
    );
    assert!(handshake(addr, &challenge).await.is_err());
    // A failing directory does not stop the listener: a later cached certificate would be served by the same server
    assert!(tokio::net::TcpStream::connect(addr).await.is_ok());
    server.shutdown().await;
}

#[tokio::test]
async fn acme_without_a_data_directory_beside_a_certificate_or_for_an_address_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    // No cache: every restart would order again and run into the authority's limits
    let err = Server::start(Config {
        acme: Some(options()),
        ..Config::default()
    })
    .await
    .err()
    .unwrap();
    assert!(err.message.contains("data directory"), "{}", err.message);
    // ACME and an operator's certificate at once
    let id = antenna_server::tls::self_signed(None, vec!["localhost".into()]).unwrap();
    let err = Server::start(Config {
        data_dir: Some(data.clone()),
        tls: Some(antenna_server::tls::server_config(id).unwrap()),
        acme: Some(options()),
        ..Config::default()
    })
    .await
    .err()
    .unwrap();
    assert!(err.message.contains("not both"), "{}", err.message);
    // Names TLS-ALPN-01 cannot prove
    for name in ["203.0.113.7", "*.example.com", "localhost"] {
        let mut o = options();
        o.domains = vec![name.to_string()];
        let r = Server::start(Config {
            data_dir: Some(data.clone()),
            acme: Some(o),
            ..Config::default()
        })
        .await;
        assert!(r.is_err(), "{name}");
    }
    // Loopback only stays (D-143): ACME does not open the listener to the world
    let r = Server::start(Config {
        data_dir: Some(data),
        listen: "0.0.0.0:0".parse().unwrap(),
        acme: Some(options()),
        ..Config::default()
    })
    .await;
    assert!(r.is_err());
}

/// A real order against a local Pebble (https://github.com/letsencrypt/pebble), which validates TLS-ALPN-01 by
/// connecting to the name's `tlsPort` (5001 by default) as its DNS resolves it. Run Pebble with that name resolving to
/// 127.0.0.1, then:
/// `ANTENNA_TEST_ACME_DIRECTORY=https://localhost:14000/dir ANTENNA_TEST_ACME_CA=pebble.minica.pem
/// ANTENNA_TEST_ACME_NAME=mbx.example.com cargo test -p antenna-server --test acme -- --ignored`
#[tokio::test]
#[ignore = "needs a local Pebble ACME server; see the doc comment"]
async fn an_order_against_a_local_pebble_yields_a_post_quantum_only_endpoint() {
    let var = |k: &str| {
        std::env::var(k).unwrap_or_else(|_| panic!("{k} is not set; see the doc comment"))
    };
    let directory = var("ANTENNA_TEST_ACME_DIRECTORY");
    let ca = antenna_server::tls::load_certs(Path::new(&var("ANTENNA_TEST_ACME_CA"))).unwrap();
    let name = var("ANTENNA_TEST_ACME_NAME");
    let port: u16 = std::env::var("ANTENNA_TEST_ACME_PORT")
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(5001);
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    let mut o = acme::Options::new(vec![name.clone()]);
    o.directory = directory;
    o.directory_roots = Some(ca);
    let server = Server::start(Config {
        data_dir: Some(data.clone()),
        listen: SocketAddr::from(([127, 0, 0, 1], port)),
        acme: Some(o),
        ..Config::default()
    })
    .await
    .unwrap();
    let c = pq(None);
    let mut served = None;
    for _ in 0..600 {
        let tcp = tokio::net::TcpStream::connect(server.addr()).await.unwrap();
        if let Ok(s) = c
            .connect(ServerName::try_from(name.clone()).unwrap(), tcp)
            .await
        {
            served = Some(s);
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let stream = served.expect("a certificate within a minute");
    let (_, conn) = stream.get_ref();
    assert_eq!(
        conn.negotiated_key_exchange_group().map(|g| g.name()),
        Some(rustls::NamedGroup::X25519MLKEM768)
    );
    let cached = std::fs::read_dir(data.join(acme::CACHE_DIR))
        .unwrap()
        .filter_map(|e| e.ok())
        .any(|e| e.file_name().to_string_lossy().starts_with("cached_cert_"));
    assert!(cached, "the certificate is kept for the next start");
    server.shutdown().await;
}
