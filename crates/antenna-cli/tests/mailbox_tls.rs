// SPDX-License-Identifier: AGPL-3.0-only
//! Offline mailboxes over TLS (MAILBOX §3, §4.4, D-148; experimental): two real `antennad` and the M1
//! `antenna-server` in the test process on loopback, its mailbox API behind TLS 1.3 with `X25519MLKEM768`.
//!
//! What is checked: messages go through a mailbox in both directions when the server is self-signed and the owner gave
//! its pin, and when it has a certificate from an authority the system trusts (WebPKI); a server at the same address
//! with another key (an impostor) gets no request, the owner sees `mailbox_tls`, and the message waits in the queue
//! until the real server is back (server only, D-189: nothing goes directly); servers with a certificate for another name, an untrusted self-signed certificate, a wrong
//! pin, only TLS 1.2 or only a classical group are not used at all.
//!
//! The WebPKI cases make a test authority the system's only one through `SSL_CERT_FILE`, which the platform verifier
//! reads on Linux (`rustls-native-certs`), as OpenSSL does; no switch of ours loosens a check. On macOS the system
//! trust store is the keychain, so those cases are Linux only.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::{
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use antenna_proto::mailbox::{MbxServer, Pin};
use antenna_server::tls::{self, Identity};
use common::*;
#[cfg(target_os = "linux")]
use rustls::crypto::aws_lc_rs::{self, kx_group};
use serde_json::Value;

/// The M1 server with TLS on its own thread and runtime; a fresh one can take the same port.
struct TlsServer {
    addr: SocketAddr,
    data_dir: PathBuf,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl TlsServer {
    fn start(listen: SocketAddr, data_dir: &Path, cfg: Arc<rustls::ServerConfig>) -> Self {
        let dir = data_dir.to_path_buf();
        let (tx, rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let server = antenna_server::Server::start(antenna_server::Config {
                    listen,
                    data_dir: Some(dir),
                    tls: Some(cfg),
                    ..Default::default()
                })
                .await
                .unwrap();
                tx.send(server.addr()).unwrap();
                let _ = tokio::task::spawn_blocking(move || stop_rx.recv()).await;
                server.shutdown().await;
            });
        });
        let addr = rx
            .recv_timeout(Duration::from_secs(20))
            .expect("mailbox server");
        Self {
            addr,
            data_dir: data_dir.to_path_buf(),
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }

    /// The URL by host name: a contact's server may not be a loopback IP literal (D-144), a name is.
    fn url(&self) -> String {
        format!("https://localhost:{}/", self.addr.port())
    }

    /// Mailboxes and blobs in the server's store: what reached it.
    fn stored(&self) -> (i64, i64) {
        let c = rusqlite::Connection::open_with_flags(
            self.data_dir.join(antenna_server::STORE_FILE),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .unwrap();
        let n = |t: &str| {
            c.query_row(&format!("SELECT count(*) FROM {t}"), [], |r| r.get(0))
                .unwrap()
        };
        (n("mailbox"), n("blob"))
    }

    fn shutdown(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

impl Drop for TlsServer {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// A test certificate authority (Linux: the system trust store is `SSL_CERT_FILE`).
#[cfg(target_os = "linux")]
struct Ca {
    issuer: rcgen::Issuer<'static, rcgen::KeyPair>,
    /// Its certificate as a PEM file, for `SSL_CERT_FILE`.
    pem: PathBuf,
}

#[cfg(target_os = "linux")]
impl Ca {
    fn new(dir: &Path) -> Self {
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
        let pem = dir.join("test-ca.pem");
        std::fs::write(&pem, cert.pem()).unwrap();
        Self {
            issuer: rcgen::Issuer::new(params, key),
            pem,
        }
    }

    /// A server certificate for these names, signed by this authority.
    fn leaf(&self, names: &[&str]) -> Identity {
        let key = rcgen::KeyPair::generate().unwrap();
        let params =
            rcgen::CertificateParams::new(names.iter().map(|n| n.to_string()).collect::<Vec<_>>())
                .unwrap();
        let cert = params.signed_by(&key, &self.issuer).unwrap();
        Identity {
            certs: vec![cert.der().clone()],
            key: rustls::pki_types::PrivateKeyDer::try_from(key.serialize_der()).unwrap(),
        }
    }
}

fn self_signed() -> Identity {
    tls::self_signed(None, vec!["localhost".into()]).unwrap()
}

/// A server configuration with other versions and groups than the server's own: what a server that does not follow
/// MAILBOX §3 offers.
#[cfg(target_os = "linux")]
fn nonconforming(
    id: Identity,
    versions: &[&'static rustls::SupportedProtocolVersion],
    groups: Vec<&'static dyn rustls::crypto::SupportedKxGroup>,
) -> Arc<rustls::ServerConfig> {
    let mut p = aws_lc_rs::default_provider();
    p.kx_groups = groups;
    let mut cfg = rustls::ServerConfig::builder_with_provider(Arc::new(p))
        .with_protocol_versions(versions)
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(id.certs, id.key)
        .unwrap();
    cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
    Arc::new(cfg)
}

fn pinned(url: &str, pin: Pin) -> String {
    MbxServer {
        url: url.to_string(),
        pin: Some(vec![pin]),
    }
    .to_spec()
}

fn node(root: &Path, name: &str, env: &[(&str, &str)]) -> Node {
    let mut n = Node::new(root, name, Net::Local);
    n.extra_env = env
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    n.start();
    n.init();
    n
}

fn restart(n: &mut Node) {
    n.start();
    n.unlock();
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn mailbox_on(n: &Node, server: &str) -> Value {
    n.owner_json(&["mailbox", "on", "--server", server])
}

fn link(n: &Node, contact: &str) -> Value {
    let st = n.json(&["mailbox"]);
    st["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|l| l["contact"] == contact)
        .cloned()
        .unwrap_or_else(|| panic!("{}: no mailbox entry for {contact}: {st}", n.name))
}

/// The code the node's status shows for a server, if its last request failed.
fn failing(n: &Node, url: &str) -> Option<String> {
    n.json(&["mailbox"])["failing"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|f| f["server"] == url)
        .map(|f| f["code"].as_str().unwrap_or_default().to_string())
}

fn wait_epochs(a: &Node, b: &Node) {
    for (x, y) in [(a, b), (b, a)] {
        wait_until(&format!("{} to know {}'s epoch", x.name, y.name), T, || {
            link(x, &y.name)["announced"] == true
                && link(y, &x.name)["peer_epoch"].as_u64().is_some()
        });
    }
}

fn texts(n: &Node, contact: &str) -> Vec<String> {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["kind"] == "text")
        .map(|m| m["text"].as_str().unwrap().to_string())
        .collect()
}

/// A message each way that only the mailbox can carry: the recipient comes back after the sender has left.
fn both_ways_through_the_mailbox(a: &mut Node, b: &mut Node, tag: &str) {
    let ab = format!("{tag}: alice to bob");
    let ba = format!("{tag}: bob to alice");
    b.stop();
    a.json(&["send", "bob", &ab, "--wait", "0"]);
    wait_until("alice's copy in bob's mailbox", T, || {
        link(a, "bob")["in_mailbox"] == 1
    });
    a.stop();
    restart(b);
    wait_until("bob to read his mailbox", T, || {
        texts(b, "alice").contains(&ab)
    });
    b.json(&["send", "alice", &ba, "--wait", "0"]);
    wait_until("bob's copy in alice's mailbox", T, || {
        link(b, "alice")["in_mailbox"] == 1
    });
    b.stop();
    restart(a);
    wait_until("alice to read her mailbox", T, || {
        texts(a, "bob").contains(&ba)
    });
    restart(b);
    wait_until("both queues to empty", T, || {
        link(a, "bob")["in_mailbox"] == 0 && link(b, "alice")["in_mailbox"] == 0
    });
}

#[test]
fn a_pinned_server_carries_messages_both_ways_and_an_impostor_gets_nothing() {
    let root = tempfile::tempdir().unwrap();
    let key_dir = root.path().join("server-key");
    std::fs::create_dir_all(&key_dir).unwrap();
    let id = tls::self_signed(Some(&key_dir), vec!["localhost".into()]).unwrap();
    let pin = id.pin().unwrap();
    let mut server = TlsServer::start(
        "127.0.0.1:0".parse().unwrap(),
        &root.path().join("server"),
        tls::server_config(id).unwrap(),
    );
    let url = server.url();
    let spec = pinned(&url, pin);
    let mut a = node(root.path(), "alice", &[]);
    let mut b = node(root.path(), "bob", &[]);
    pair(&a, &b, 3);
    mailbox_on(&a, &spec);
    mailbox_on(&b, &spec);
    wait_epochs(&a, &b);
    assert_eq!(link(&a, "bob")["writes"], "mailbox");
    both_ways_through_the_mailbox(&mut a, &mut b, "pinned");
    assert_eq!(failing(&a, &url), None);

    // Another key answers at the same address: the reads and writes of both nodes stop at the handshake
    let addr = server.addr;
    server.shutdown();
    let impostor = TlsServer::start(
        addr,
        &root.path().join("impostor"),
        tls::server_config(self_signed()).unwrap(),
    );
    for n in [&a, &b] {
        wait_until(&format!("{} to refuse the impostor", n.name), 2 * T, || {
            failing(n, &url).as_deref() == Some("mailbox_tls")
        });
    }
    b.stop();
    a.json(&["send", "bob", "not for the impostor", "--wait", "0"]);
    // Server only (D-189): the message waits for bob's mailbox; nothing goes to the impostor
    std::thread::sleep(Duration::from_secs(5));
    assert_eq!(link(&a, "bob")["in_mailbox"], 0);
    assert_eq!(failing(&a, &url).as_deref(), Some("mailbox_tls"));
    assert_eq!(impostor.stored(), (0, 0), "nothing reached the impostor");
    // Bob comes back while the impostor still answers: it reads nothing there and gets nothing from it
    restart(&mut b);
    wait_until("bob to refuse the impostor again", 2 * T, || {
        failing(&b, &url).as_deref() == Some("mailbox_tls")
    });
    assert!(!texts(&b, "alice").contains(&"not for the impostor".to_string()));
    assert_eq!(impostor.stored(), (0, 0), "nothing reached the impostor");
    // The real server is back at the same address with its pinned key: the message goes through it
    let mut impostor = impostor;
    impostor.shutdown();
    let id = tls::self_signed(Some(&key_dir), vec!["localhost".into()]).unwrap();
    assert_eq!(id.pin().unwrap(), pin, "the same key");
    let _server = TlsServer::start(
        addr,
        &root.path().join("server"),
        tls::server_config(id).unwrap(),
    );
    wait_until("the delivery through the real server", 3 * T, || {
        texts(&b, "alice").contains(&"not for the impostor".to_string())
    });
    assert_eq!(impostor.stored(), (0, 0), "nothing reached the impostor");
}

#[cfg(target_os = "linux")]
#[test]
fn a_server_with_a_certificate_from_a_trusted_authority_carries_messages_both_ways() {
    let root = tempfile::tempdir().unwrap();
    let ca = Ca::new(root.path());
    let server = TlsServer::start(
        "127.0.0.1:0".parse().unwrap(),
        &root.path().join("server"),
        tls::server_config(ca.leaf(&["localhost"])).unwrap(),
    );
    let env = [("SSL_CERT_FILE", ca.pem.to_str().unwrap())];
    let mut a = node(root.path(), "alice", &env);
    let mut b = node(root.path(), "bob", &env);
    pair(&a, &b, 3);
    mailbox_on(&a, &server.url());
    mailbox_on(&b, &server.url());
    wait_epochs(&a, &b);
    both_ways_through_the_mailbox(&mut a, &mut b, "webpki");
    assert_eq!(failing(&a, &server.url()), None);
    assert_eq!(failing(&b, &server.url()), None);
}

#[cfg(target_os = "linux")]
#[test]
fn servers_that_fail_the_tls_check_are_not_used() {
    let root = tempfile::tempdir().unwrap();
    let ca = Ca::new(root.path());
    let env = [("SSL_CERT_FILE", ca.pem.to_str().unwrap())];
    let good = TlsServer::start(
        "127.0.0.1:0".parse().unwrap(),
        &root.path().join("good"),
        tls::server_config(ca.leaf(&["localhost"])).unwrap(),
    );
    let a = node(root.path(), "alice", &env);
    let b = node(root.path(), "bob", &env);
    pair(&a, &b, 3);
    // bob's node takes mailboxes, so alice's tries to create hers for him on each server below
    mailbox_on(&b, &good.url());

    let other = self_signed().pin().unwrap();
    let cases: Vec<(&str, Arc<rustls::ServerConfig>, Option<Pin>)> = vec![
        (
            "a certificate for another name",
            tls::server_config(ca.leaf(&["mbx.example.com"])).unwrap(),
            None,
        ),
        (
            "a self-signed certificate without a pin",
            tls::server_config(self_signed()).unwrap(),
            None,
        ),
        (
            "a self-signed certificate with a wrong pin",
            tls::server_config(self_signed()).unwrap(),
            Some(other),
        ),
        (
            "only TLS 1.2",
            nonconforming(
                ca.leaf(&["localhost"]),
                &[&rustls::version::TLS12],
                vec![kx_group::X25519, kx_group::SECP256R1],
            ),
            None,
        ),
        (
            "only a classical group",
            nonconforming(
                ca.leaf(&["localhost"]),
                &[&rustls::version::TLS13],
                vec![kx_group::X25519, kx_group::SECP256R1],
            ),
            None,
        ),
    ];
    for (i, (what, cfg, pin)) in cases.into_iter().enumerate() {
        let bad = TlsServer::start(
            "127.0.0.1:0".parse().unwrap(),
            &root.path().join(format!("bad{i}")),
            cfg,
        );
        let url = bad.url();
        let spec = match pin {
            Some(p) => pinned(&url, p),
            None => url.clone(),
        };
        mailbox_on(&a, &spec);
        wait_until(&format!("alice to refuse {what}"), T, || {
            failing(&a, &url).as_deref() == Some("mailbox_tls")
        });
        assert_eq!(bad.stored(), (0, 0), "{what}: nothing reached the server");
        let l = link(&a, "bob");
        assert!(l["epoch"].is_null(), "{what}: no epoch on it: {l}");
        assert!(
            link(&b, "alice")["peer_epoch"].is_null(),
            "{what}: bob learns of no mailbox"
        );
    }

    // The same nodes with a server that passes: the epoch is created and announced
    mailbox_on(&a, &good.url());
    wait_epochs(&a, &b);
    assert_eq!(failing(&a, &good.url()), None);
}
