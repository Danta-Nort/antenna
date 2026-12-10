// SPDX-License-Identifier: AGPL-3.0-only
//! What the `antenna-server` binary writes about its clients: nothing that names them (MAILBOX Q-M5 a, D-160). The
//! binary runs as deployed, behind a front that sends the PROXY header (D-161), with its log at the most verbose level;
//! a client does everything a node does (create, put, get, ack, delete) and every refusal a stranger can cause, and its
//! whole stderr is then searched for the client's address and port, the front's address, every capability and its
//! hash in hex and base64, and the blob's bytes. With the `directory` role on (D-171), a client also creates, looks up,
//! updates and deletes a name and causes the directory's refusals; the log then holds no name, no key and no
//! signature either.

mod common;

use std::io::{BufRead, BufReader};
use std::net::SocketAddr;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use antenna_server::{pow, proxy};
use common::{Reply, b, caps, create_body, enc, get, get_req, get_u, map, put_req, u};
use http_body_util::{BodyExt, Full};
use hyper::body::Bytes;
use hyper::{Method, Request};
use hyper_util::rt::TokioIo;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::aws_lc_rs::{self, kx_group};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use tokio::io::AsyncWriteExt;
use tokio_rustls::TlsConnector;

const BIN: &str = env!("CARGO_BIN_EXE_antenna-server");

/// The client as the front announces it; documentation range, a port nothing else uses.
const CLIENT: &str = "203.0.113.77:47431";

/// Kills the child by PID when the test ends, however it ends.
struct Child(std::process::Child);

impl Drop for Child {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Any certificate: this test is about what the server writes, the pin check has its own tests (`binary.rs`).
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
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        aws_lc_rs::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

fn connector(groups: Vec<&'static dyn rustls::crypto::SupportedKxGroup>) -> TlsConnector {
    let mut p = aws_lc_rs::default_provider();
    p.kx_groups = groups;
    let cfg = rustls::ClientConfig::builder_with_provider(Arc::new(p))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .expect("versions")
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(AnyCert))
        .with_no_client_auth();
    TlsConnector::from(Arc::new(cfg))
}

/// One request through "the front": the PROXY header for [`CLIENT`], then TLS, then HTTP. `None` when the server
/// closes the connection.
async fn call(addr: SocketAddr, method: Method, path: &str, body: Vec<u8>) -> Option<Reply> {
    let mut tcp = tokio::net::TcpStream::connect(addr).await.ok()?;
    let client: SocketAddr = CLIENT.parse().ok()?;
    tcp.write_all(&proxy::header(client, addr)).await.ok()?;
    let tls = connector(vec![kx_group::X25519MLKEM768])
        .connect(ServerName::try_from("localhost").ok()?, tcp)
        .await
        .ok()?;
    let (mut send, conn) = hyper::client::conn::http1::handshake(TokioIo::new(tls))
        .await
        .ok()?;
    tokio::spawn(conn);
    let req = Request::builder()
        .method(method)
        .uri(path)
        .header("host", "localhost")
        .body(Full::new(Bytes::from(body)))
        .ok()?;
    let resp = send.send_request(req).await.ok()?;
    let status = resp.status().as_u16();
    let body = resp.into_body().collect().await.ok()?.to_bytes().to_vec();
    Some(Reply {
        status,
        body,
        retry_after: None,
    })
}

async fn post(addr: SocketAddr, op: &str, v: &ciborium::Value) -> Reply {
    call(addr, Method::POST, &format!("/mbx/v1/{op}"), enc(v))
        .await
        .expect("an answer")
}

/// Every form a 32-byte secret or its hash could take in a log line.
fn forms(bytes: &[u8]) -> Vec<String> {
    vec![
        data_encoding::HEXLOWER.encode(bytes),
        data_encoding::HEXUPPER.encode(bytes),
        data_encoding::BASE64.encode(bytes),
        data_encoding::BASE64URL_NOPAD.encode(bytes),
        format!("{bytes:?}"),
    ]
}

#[tokio::test]
async fn the_server_writes_no_client_address_capability_or_blob() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let log_path = tmp.path().join("stderr.log");
    let log = std::fs::File::create(&log_path).expect("log file");
    let mut child = Child(
        Command::new(BIN)
            .args(["--proxy-protocol", "--directory", "--data-dir"])
            .arg(tmp.path().join("data"))
            .env("ANTENNA_SERVER_LOG", "trace")
            .stdout(Stdio::piped())
            .stderr(Stdio::from(log))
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
    let ready: serde_json::Value = serde_json::from_str(line.trim()).expect("ready line");
    assert_eq!(ready["directory"], ready["mailbox"]);
    let a: SocketAddr = ready["mailbox"]
        .as_str()
        .expect("mailbox URL")
        .trim_start_matches("https://")
        .trim_end_matches('/')
        .parse()
        .expect("address");

    // A node's whole round: create with a proof of work, put, get, ack, get again, delete
    let (rcap, wcap) = caps(77);
    let info = call(a, Method::GET, "/mbx/v1/info", vec![])
        .await
        .expect("info")
        .value();
    let p = get(&info, "pow").expect("pow").clone();
    let challenge = match get(&p, "challenge") {
        Some(ciborium::Value::Bytes(c)) => <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes"),
        other => panic!("challenge: {other:?}"),
    };
    let body = create_body(&rcap, &wcap, vec![]);
    let nonce = pow::solve(&challenge, &body, get_u(&p, "bits") as u32);
    let create = map(vec![
        ("req", b(&body)),
        (
            "pow",
            map(vec![("challenge", b(&challenge)), ("nonce", u(nonce))]),
        ),
    ]);
    assert_eq!(post(a, "create", &create).await.status, 200);
    let blob = b"a blob only the recipient can open, marker 6f1c";
    assert_eq!(post(a, "put", &put_req(&wcap, blob)).await.status, 200);
    assert_eq!(post(a, "get", &get_req(&rcap, 0)).await.status, 200);
    let ack = map(vec![("v", u(1)), ("rcap", b(&rcap)), ("through", u(1))]);
    assert_eq!(post(a, "ack", &ack).await.status, 200);
    assert_eq!(post(a, "get", &get_req(&rcap, 0)).await.status, 200);

    // What a stranger can cause: a wrong capability, a replayed proof, garbage, a path made of a capability and of the
    // client's own address, a wrong method; a connection without the header; a client without the post-quantum group
    let stranger = caps(78);
    assert_eq!(
        post(a, "put", &put_req(&stranger.1, blob)).await.status,
        404
    );
    assert_eq!(post(a, "create", &create).await.status, 403);
    assert_eq!(
        call(a, Method::POST, "/mbx/v1/put", b"\xff\x00garbage".to_vec())
            .await
            .expect("answer")
            .status,
        400
    );
    let hex_rcap = data_encoding::HEXLOWER.encode(&rcap);
    for path in [
        format!("/mbx/v1/{hex_rcap}"),
        "/mbx/v1/203.0.113.77".to_string(),
    ] {
        let r = call(a, Method::GET, &path, vec![]).await.expect("answer");
        assert_eq!(r.status, 404);
    }
    let r = call(a, Method::GET, "/mbx/v1/put", vec![])
        .await
        .expect("answer");
    assert_eq!(r.status, 405);
    let mut plain = tokio::net::TcpStream::connect(a).await.expect("connect");
    plain
        .write_all(b"GET /mbx/v1/info HTTP/1.1\r\nhost: 203.0.113.77\r\n\r\n")
        .await
        .expect("write");
    let mut tcp = tokio::net::TcpStream::connect(a).await.expect("connect");
    let client: SocketAddr = CLIENT.parse().expect("client");
    tcp.write_all(&proxy::header(client, a))
        .await
        .expect("header");
    let classical = connector(vec![kx_group::X25519])
        .connect(ServerName::try_from("localhost").expect("name"), tcp)
        .await;
    assert!(classical.is_err(), "a classical group is refused");
    let delete = map(vec![("v", u(1)), ("rcap", b(&rcap))]);
    assert_eq!(post(a, "delete", &delete).await.status, 200);
    let dir_secrets = directory_round(a).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    drop(plain);
    drop(child);

    let raw = std::fs::read_to_string(&log_path).expect("log");
    // Each line's own timestamp goes before the search: its digits could match a port by chance
    let log = raw
        .lines()
        .map(|l| match l.split_once(' ') {
            Some((t, rest)) if t.contains('T') && t.ends_with('Z') => rest,
            _ => l,
        })
        .collect::<Vec<_>>()
        .join("\n");
    // The scan sees the log: the most verbose level wrote the refusals (the control of the assertions below)
    assert!(log.contains("mailbox: refused"), "{log}");
    assert!(
        log.contains("dir-name")
            && log.contains("dir-qr")
            && log.contains("dir-profile")
            && log.contains("bad_signature")
            && log.contains("taken"),
        "{log}"
    );
    assert!(
        log.contains("unknown") && log.contains("pow_invalid"),
        "{log}"
    );
    let mut secrets = vec![
        "203.0.113.77".to_string(),
        "47431".to_string(),
        "127.0.0.1".to_string(),
        String::from_utf8_lossy(blob).into_owned(),
        "marker 6f1c".to_string(),
    ];
    for s in [
        &rcap[..],
        &wcap[..],
        &pow::read_id(&rcap)[..],
        &pow::write_id(&wcap)[..],
        &stranger.1[..],
    ] {
        secrets.extend(forms(s));
    }
    secrets.extend(dir_secrets);
    for s in &secrets {
        assert!(!log.contains(s.as_str()), "the log names {s:?}:\n{log}");
    }
}

/// A node's whole round with the directory (D-171) and what a stranger can cause there: create with a proof of work,
/// look up a name that exists and one that does not, update, a record signed by another key, a name of another key, a
/// delete by another key, an invalid name, then delete. Returns every form the names, keys and signatures could take in
/// a log.
async fn directory_round(a: SocketAddr) -> Vec<String> {
    use antenna_proto::directory::{
        self as dir, DeleteRequest, DirInfo, DirRecord, Pow, PutRequest, SignedRecord,
    };
    use ed25519_dalek::{Signer, SigningKey};
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("time")
        .as_secs();
    let (owner, stranger) = (
        SigningKey::from_bytes(&[0x71; 32]),
        SigningKey::from_bytes(&[0x72; 32]),
    );
    let name = "zelda_7f3c";
    let rec = |k: &SigningKey, seq| DirRecord {
        v: 1,
        name: name.into(),
        endpoint: k.verifying_key().to_bytes(),
        secret: [0x73; 32],
        relay: "https://relay-9d41.example.com./".into(),
        seq,
        created: now,
    };
    let signed = |by: &SigningKey, r: &DirRecord| {
        let record = r.encode().expect("record");
        let sig = by.sign(&dir::record_signing_bytes(&record)).to_bytes();
        (SignedRecord { record, sig }.encode().expect("signed"), sig)
    };
    let path = format!("/dir/v1/name/{name}");
    let put = |body: Vec<u8>| {
        let path = path.clone();
        async move {
            call(a, Method::PUT, &path, body)
                .await
                .expect("an answer")
                .status
        }
    };
    let info: DirInfo = antenna_proto::from_cbor(
        &call(a, Method::GET, "/dir/v1/info", vec![])
            .await
            .expect("info")
            .body,
    )
    .expect("dir-info");
    let (first, sig1) = signed(&owner, &rec(&owner, 1));
    let nonce = pow::solve_labeled(
        pow::DIRECTORY_LABEL,
        &info.pow.challenge,
        &first,
        info.pow.bits,
    );
    let body = PutRequest {
        req: first,
        pow: Some(Pow {
            challenge: info.pow.challenge,
            nonce,
        }),
    };
    assert_eq!(put(body.encode().expect("put")).await, 200);
    let hit = call(a, Method::GET, &path, vec![]).await.expect("answer");
    assert_eq!(hit.status, 200);
    let miss = call(a, Method::GET, "/dir/v1/name/nobody_9e2d", vec![])
        .await
        .expect("answer");
    assert_eq!(miss.status, 404);
    let (second, sig2) = signed(&owner, &rec(&owner, 2));
    let update = PutRequest {
        req: second,
        pow: None,
    };
    assert_eq!(put(update.encode().expect("put")).await, 200);
    let prof_out = profile_round(a, name, &owner, &stranger, now).await;
    let (forged, sig3) = signed(&stranger, &rec(&owner, 3));
    let forged = PutRequest {
        req: forged,
        pow: None,
    };
    assert_eq!(put(forged.encode().expect("put")).await, 403);
    let (other, sig4) = signed(&stranger, &rec(&stranger, 3));
    let other = PutRequest {
        req: other,
        pow: None,
    };
    assert_eq!(put(other.encode().expect("put")).await, 409);
    let del = |by: &SigningKey, seq| {
        let sig = by.sign(&dir::delete_signing_bytes(name, seq)).to_bytes();
        (DeleteRequest { seq, sig }.encode().expect("delete"), sig)
    };
    let (bad_del, sig5) = del(&stranger, 3);
    let r = call(a, Method::DELETE, &path, bad_del)
        .await
        .expect("answer");
    assert_eq!(r.status, 403);
    let r = call(a, Method::GET, "/dir/v1/name/Bad__Name_5c2e", vec![])
        .await
        .expect("answer");
    assert_eq!(r.status, 400);
    let (good_del, sig6) = del(&owner, 3);
    let r = call(a, Method::DELETE, &path, good_del)
        .await
        .expect("answer");
    assert_eq!(r.status, 200);

    // A short QR code's record (PROTOCOL §29.9): published, served, a miss and a malformed one
    let (qr_body, qr_id, qr_sig) = {
        use antenna_proto::short_invite::{self as qr, QrRecord, SignedQrRecord};
        let record = QrRecord {
            v: 1,
            endpoint: stranger.verifying_key().to_bytes(),
            relay: "https://relay-4be1.example.com./".into(),
            expires: now + 600,
        }
        .encode()
        .expect("record");
        let sig = stranger.sign(&qr::record_signing_bytes(&record)).to_bytes();
        let id = qr::id_text(&antenna_server::qr_records::record_id(&record));
        let body = SignedQrRecord { record, sig }.encode().expect("signed");
        (body, id, sig)
    };
    let qr_path = format!("/dir/v1/qr/{qr_id}");
    let r = call(a, Method::PUT, &qr_path, qr_body)
        .await
        .expect("answer");
    assert_eq!(r.status, 200);
    let r = call(a, Method::GET, &qr_path, vec![])
        .await
        .expect("answer");
    assert_eq!(r.status, 200);
    let r = call(
        a,
        Method::GET,
        "/dir/v1/qr/7777777777777777777777777q",
        vec![],
    )
    .await
    .expect("answer");
    assert_eq!(r.status, 404);
    let r = call(a, Method::PUT, &qr_path, vec![0xa0])
        .await
        .expect("answer");
    assert_eq!(r.status, 400);

    let mut out = vec![
        qr_id.clone(),
        qr_id.to_ascii_uppercase(),
        "7777777777777777777777777q".to_string(),
        "relay-4be1".to_string(),
        data_encoding::HEXLOWER.encode(&qr_sig),
        name.to_string(),
        "zelda".to_string(),
        "7f3c".to_string(),
        "nobody_9e2d".to_string(),
        "9e2d".to_string(),
        "Bad__Name".to_string(),
        "5c2e".to_string(),
        "relay-9d41".to_string(),
    ];
    for k in [&owner, &stranger] {
        out.extend(forms(&k.verifying_key().to_bytes()));
    }
    out.extend(forms(&[0x73; 32]));
    out.extend(prof_out);
    for s in [sig1, sig2, sig3, sig4, sig5, sig6] {
        out.extend(forms(&s[..32]));
        out.push(data_encoding::HEXLOWER.encode(&s));
    }
    out
}

/// The public profile of a name (D-207): published, looked up, a forged one, taken down. Returns what of it could
/// show in a log: the display name, the drawn id, the signatures.
async fn profile_round(
    a: SocketAddr,
    name: &str,
    owner: &ed25519_dalek::SigningKey,
    stranger: &ed25519_dalek::SigningKey,
    now: u64,
) -> Vec<String> {
    use antenna_proto::dir_profile::{self as prof, DirProfile, SignedProfile};
    use antenna_proto::directory::DeleteRequest;
    use ed25519_dalek::Signer;
    let path = format!("/dir/v1/profile/{name}");
    let p = DirProfile {
        v: 1,
        name: name.into(),
        display: Some("Quentin 8a1f".into()),
        kind: prof::KIND_PERSON.into(),
        drawn: Some("set1/owl".into()),
        picture: None,
        seq: 1,
        created: now,
    };
    let bytes = p.encode().expect("profile");
    let mut out = vec![
        "Quentin".to_string(),
        "8a1f".to_string(),
        "set1/owl".to_string(),
    ];
    for by in [stranger, owner] {
        let sig = by.sign(&prof::profile_signing_bytes(&bytes)).to_bytes();
        let body = SignedProfile {
            profile: bytes.clone(),
            sig,
        }
        .encode()
        .expect("signed");
        let status = call(a, Method::PUT, &path, body)
            .await
            .expect("answer")
            .status;
        assert_eq!(
            status,
            if by.verifying_key() == owner.verifying_key() {
                200
            } else {
                403
            }
        );
        out.extend(forms(&sig[..32]));
        out.push(data_encoding::HEXLOWER.encode(&sig));
    }
    let hit = call(a, Method::GET, &path, vec![]).await.expect("answer");
    assert_eq!(hit.status, 200);
    let sig = owner.sign(&prof::delete_signing_bytes(name, 2)).to_bytes();
    let body = DeleteRequest { seq: 2, sig }.encode().expect("delete");
    let r = call(a, Method::DELETE, &path, body).await.expect("answer");
    assert_eq!(r.status, 200);
    out.extend(forms(&sig[..32]));
    out
}

/// The `push` role as deployed (D-163): a device's whole registration, a wake, a token Apple calls gone, and what a
/// stranger can cause; the log holds no token, no handle, no code and no address.
#[tokio::test]
async fn the_push_role_writes_no_token_handle_code_or_address() {
    use common::apns::{FakeApns, KEY_ID, TEAM_ID, key_file};
    let tmp = tempfile::tempdir().expect("tempdir");
    let (key, public) = key_file(tmp.path());
    let fake = FakeApns::start(public).await;
    let log_path = tmp.path().join("stderr.log");
    let log = std::fs::File::create(&log_path).expect("log file");
    let mut child = Child(
        Command::new(BIN)
            .args([
                "--proxy-protocol",
                "--push-app",
                "com.example.antenna",
                "--apns-key-id",
                KEY_ID,
            ])
            .args([
                "--apns-team-id",
                TEAM_ID,
                "--test-apns-endpoint",
                &fake.url(),
                "--apns-key-file",
            ])
            .arg(&key)
            .arg("--data-dir")
            .arg(tmp.path().join("data"))
            .env("ANTENNA_SERVER_LOG", "trace")
            .stdout(Stdio::piped())
            .stderr(Stdio::from(log))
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
    let ready: serde_json::Value = serde_json::from_str(line.trim()).expect("ready line");
    let url = ready["mailbox"].as_str().expect("mailbox URL").to_owned();
    let a: SocketAddr = url
        .trim_start_matches("https://")
        .trim_end_matches('/')
        .parse()
        .expect("address");
    let push = |op: &'static str, v: ciborium::Value| async move {
        call(a, Method::POST, &format!("/push/v1/{op}"), enc(&v))
            .await
            .expect("an answer")
    };
    let token = "c0ffee".repeat(10) + "abcd";
    let device = |code: Option<&[u8]>| {
        let mut f = vec![
            ("v", u(1)),
            ("p", ciborium::Value::Text("apns".into())),
            ("t", ciborium::Value::Text(token.clone())),
            ("app", ciborium::Value::Text("com.example.antenna".into())),
        ];
        if let Some(c) = code {
            f.push(("code", b(c)));
            f.push(("count", u(2)));
        }
        map(f)
    };

    // Register: verify with a proof of work, the code from the push, two handles
    let info = call(a, Method::GET, "/push/v1/info", vec![])
        .await
        .expect("info")
        .value();
    let p = get(&info, "pow").expect("pow").clone();
    let challenge = match get(&p, "challenge") {
        Some(ciborium::Value::Bytes(c)) => <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes"),
        other => panic!("challenge: {other:?}"),
    };
    let body = enc(&device(None));
    let nonce = pow::solve(&challenge, &body, get_u(&p, "bits") as u32);
    let verify = map(vec![
        ("req", b(&body)),
        (
            "pow",
            map(vec![("challenge", b(&challenge)), ("nonce", u(nonce))]),
        ),
    ]);
    assert_eq!(push("verify", verify.clone()).await.status, 200);
    let code = fake.wait_for(1, Duration::from_secs(5)).await[0]
        .code()
        .expect("code");
    let r = push("handles", device(Some(&code))).await;
    assert_eq!(r.status, 200);
    let handles: Vec<Vec<u8>> = match get(&r.value(), "handles") {
        Some(ciborium::Value::Array(h)) => h
            .iter()
            .map(|x| match x {
                ciborium::Value::Bytes(x) => x.clone(),
                other => panic!("{other:?}"),
            })
            .collect(),
        other => panic!("handles: {other:?}"),
    };

    // A mailbox with the first handle; a message wakes the device; then Apple calls the token gone
    let (rcap, wcap) = caps(91);
    let target = map(vec![
        ("gateway", ciborium::Value::Text(url.clone())),
        ("handle", b(&handles[0])),
    ]);
    let cbody = create_body(&rcap, &wcap, vec![("push", target)]);
    let info = call(a, Method::GET, "/mbx/v1/info", vec![])
        .await
        .expect("info")
        .value();
    let p = get(&info, "pow").expect("pow").clone();
    let challenge = match get(&p, "challenge") {
        Some(ciborium::Value::Bytes(c)) => <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes"),
        other => panic!("challenge: {other:?}"),
    };
    let nonce = pow::solve(&challenge, &cbody, get_u(&p, "bits") as u32);
    let create = map(vec![
        ("req", b(&cbody)),
        (
            "pow",
            map(vec![("challenge", b(&challenge)), ("nonce", u(nonce))]),
        ),
    ]);
    assert_eq!(post(a, "create", &create).await.status, 200);
    assert_eq!(
        post(a, "put", &put_req(&wcap, b"blob one")).await.status,
        200
    );
    assert_eq!(fake.wait_for(2, Duration::from_secs(5)).await.len(), 2);
    fake.set_gone(&token);
    tokio::time::sleep(Duration::from_millis(2300)).await;
    assert_eq!(
        post(a, "put", &put_req(&wcap, b"blob two")).await.status,
        200
    );
    assert_eq!(fake.wait_for(3, Duration::from_secs(5)).await.len(), 3);

    // What a stranger can cause: a replayed proof, a wrong code, a forged handle, the gone token woken over HTTP,
    // garbage, and a path made of the token
    assert_eq!(push("verify", verify).await.status, 403);
    assert_eq!(push("handles", device(Some(&[7u8; 16]))).await.status, 403);
    let mut forged = handles[1].clone();
    forged[40] ^= 0x55;
    assert_eq!(
        push("wake", map(vec![("v", u(1)), ("handle", b(&forged))]))
            .await
            .status,
        404
    );
    // After the 2 s of the last push, so it is sent and not merged into one
    tokio::time::sleep(Duration::from_millis(2300)).await;
    assert_eq!(
        push("wake", map(vec![("v", u(1)), ("handle", b(&handles[1]))]))
            .await
            .status,
        410
    );
    let r = call(
        a,
        Method::POST,
        "/push/v1/wake",
        b"\xff\x00garbage".to_vec(),
    )
    .await
    .expect("answer");
    assert_eq!(r.status, 400);
    let r = call(a, Method::GET, &format!("/push/v1/{token}"), vec![])
        .await
        .expect("answer");
    assert_eq!(r.status, 404);
    tokio::time::sleep(Duration::from_millis(300)).await;
    drop(child);

    let raw = std::fs::read_to_string(&log_path).expect("log");
    let log = raw
        .lines()
        .map(|l| match l.split_once(' ') {
            Some((t, rest)) if t.contains('T') && t.ends_with('Z') => rest,
            _ => l,
        })
        .collect::<Vec<_>>()
        .join("\n");
    // The scan sees the log: the refusals of the gateway are there (the control of the assertions below)
    for seen in [
        "op=\"verify\"",
        "op=\"handles\"",
        "op=\"wake\"",
        "forbidden",
        "gone",
    ] {
        assert!(log.contains(seen), "{seen} not in the log:\n{log}");
    }
    let mut secrets = vec![
        token.clone(),
        token.to_uppercase(),
        "c0ffee".to_string(),
        "203.0.113.77".to_string(),
        "47431".to_string(),
        "127.0.0.1".to_string(),
    ];
    for s in [
        &code[..],
        &handles[0][..],
        &handles[1][..],
        &forged[..],
        &rcap[..],
        &wcap[..],
    ] {
        secrets.extend(forms(s));
    }
    // A handle's sealed part on its own, in case a log printed a slice of it
    secrets.extend(forms(&handles[0][33..65]));
    for s in &secrets {
        assert!(!log.contains(s.as_str()), "the log names {s:?}:\n{log}");
    }
}

/// The `push` role's UnifiedPush platform as deployed (D-169), with the debug-only loopback switch: a phone's whole
/// registration, a wake, an endpoint the distributor calls gone, and what a stranger can cause (endpoints on this
/// host's networks, a wrong code, a forged handle); the log holds no endpoint, no key, no code, no handle and no
/// address.
#[tokio::test]
async fn the_unifiedpush_platform_writes_no_endpoint_keys_code_or_address() {
    use common::up::{Device, FakeUp};
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeUp::start().await;
    let log_path = tmp.path().join("stderr.log");
    let log = std::fs::File::create(&log_path).expect("log file");
    let mut child = Child(
        Command::new(BIN)
            .args([
                "--proxy-protocol",
                "--push-app",
                "com.example.antenna",
                "--unifiedpush",
                "--test-unifiedpush-loopback",
                "--data-dir",
            ])
            .arg(tmp.path().join("data"))
            .env("ANTENNA_SERVER_LOG", "trace")
            .stdout(Stdio::piped())
            .stderr(Stdio::from(log))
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
    let ready: serde_json::Value = serde_json::from_str(line.trim()).expect("ready line");
    let url = ready["mailbox"].as_str().expect("mailbox URL").to_owned();
    let a: SocketAddr = url
        .trim_start_matches("https://")
        .trim_end_matches('/')
        .parse()
        .expect("address");
    let push = |op: &'static str, v: ciborium::Value| async move {
        call(a, Method::POST, &format!("/push/v1/{op}"), enc(&v))
            .await
            .expect("an answer")
    };
    let phone = Device::new();
    let topic = "upZq7SecretTopicXy";
    let endpoint = fake.endpoint(topic);
    let device = |t: &str, code: Option<&[u8]>| {
        let mut f = vec![
            ("v", u(1)),
            ("p", ciborium::Value::Text("up".into())),
            ("t", ciborium::Value::Text(t.into())),
            (
                "k",
                map(vec![
                    ("p256dh", b(&phone.p256dh())),
                    ("auth", b(&phone.auth)),
                ]),
            ),
            ("app", ciborium::Value::Text("com.example.antenna".into())),
        ];
        if let Some(c) = code {
            f.push(("code", b(c)));
            f.push(("count", u(2)));
        }
        map(f)
    };
    let verify = |t: String| async move {
        let info = call(a, Method::GET, "/push/v1/info", vec![])
            .await
            .expect("info")
            .value();
        let p = get(&info, "pow").expect("pow").clone();
        let challenge = match get(&p, "challenge") {
            Some(ciborium::Value::Bytes(c)) => {
                <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes")
            }
            other => panic!("challenge: {other:?}"),
        };
        let body = enc(&device(&t, None));
        let nonce = pow::solve(&challenge, &body, get_u(&p, "bits") as u32);
        let req = map(vec![
            ("req", b(&body)),
            (
                "pow",
                map(vec![("challenge", b(&challenge)), ("nonce", u(nonce))]),
            ),
        ]);
        push("verify", req).await
    };

    // Register: verify, the code from the push, two handles
    assert_eq!(verify(endpoint.clone()).await.status, 200);
    let pushed = fake.wait_for(1, Duration::from_secs(5)).await;
    let code = phone.decrypt(&pushed[0].body).expect("the code");
    let r = push("handles", device(&endpoint, Some(&code))).await;
    assert_eq!(r.status, 200);
    let handles: Vec<Vec<u8>> = match get(&r.value(), "handles") {
        Some(ciborium::Value::Array(h)) => h
            .iter()
            .map(|x| match x {
                ciborium::Value::Bytes(x) => x.clone(),
                other => panic!("{other:?}"),
            })
            .collect(),
        other => panic!("handles: {other:?}"),
    };

    // A mailbox with the first handle; a message wakes the phone; then the distributor calls the endpoint gone
    let (rcap, wcap) = caps(92);
    let target = map(vec![
        ("gateway", ciborium::Value::Text(url.clone())),
        ("handle", b(&handles[0])),
    ]);
    let cbody = create_body(&rcap, &wcap, vec![("push", target)]);
    let info = call(a, Method::GET, "/mbx/v1/info", vec![])
        .await
        .expect("info")
        .value();
    let p = get(&info, "pow").expect("pow").clone();
    let challenge = match get(&p, "challenge") {
        Some(ciborium::Value::Bytes(c)) => <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes"),
        other => panic!("challenge: {other:?}"),
    };
    let nonce = pow::solve(&challenge, &cbody, get_u(&p, "bits") as u32);
    let create = map(vec![
        ("req", b(&cbody)),
        (
            "pow",
            map(vec![("challenge", b(&challenge)), ("nonce", u(nonce))]),
        ),
    ]);
    assert_eq!(post(a, "create", &create).await.status, 200);
    assert_eq!(
        post(a, "put", &put_req(&wcap, b"blob one")).await.status,
        200
    );
    let pushed = fake.wait_for(2, Duration::from_secs(5)).await;
    assert_eq!(phone.decrypt(&pushed[1].body), Some(vec![0x01]));
    fake.set_gone(topic);
    tokio::time::sleep(Duration::from_millis(2300)).await;
    assert_eq!(
        post(a, "put", &put_req(&wcap, b"blob two")).await.status,
        200
    );
    assert_eq!(fake.wait_for(3, Duration::from_secs(5)).await.len(), 3);

    // What a stranger can cause: endpoints on this host's networks, a wrong code, a forged handle, the gone endpoint
    // woken over HTTP
    for t in [
        "https://10.0.0.1/upStranger".to_string(),
        "https://localhost/upStranger".to_string(),
        format!("https://127.0.0.1:{}/upStranger", fake.addr.port()),
    ] {
        assert_eq!(verify(t).await.status, 400);
    }
    assert_eq!(
        push("handles", device(&endpoint, Some(&[7u8; 16])))
            .await
            .status,
        403
    );
    let mut forged = handles[1].clone();
    forged[40] ^= 0x55;
    assert_eq!(
        push("wake", map(vec![("v", u(1)), ("handle", b(&forged))]))
            .await
            .status,
        404
    );
    tokio::time::sleep(Duration::from_millis(2300)).await;
    assert_eq!(
        push("wake", map(vec![("v", u(1)), ("handle", b(&handles[1]))]))
            .await
            .status,
        410
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    drop(child);

    let raw = std::fs::read_to_string(&log_path).expect("log");
    let log = raw
        .lines()
        .map(|l| match l.split_once(' ') {
            Some((t, rest)) if t.contains('T') && t.ends_with('Z') => rest,
            _ => l,
        })
        .collect::<Vec<_>>()
        .join("\n");
    // The scan sees the log: the gateway's answers are there (the control of the assertions below)
    for seen in [
        "op=\"verify\"",
        "op=\"handles\"",
        "op=\"wake\"",
        "bad_request",
        "forbidden",
        "gone",
    ] {
        assert!(log.contains(seen), "{seen} not in the log:\n{log}");
    }
    let mut secrets = vec![
        endpoint.clone(),
        topic.to_string(),
        "upStranger".to_string(),
        "10.0.0.1".to_string(),
        format!(":{}", fake.addr.port()),
        "127.0.0.1".to_string(),
        "203.0.113.77".to_string(),
        "47431".to_string(),
    ];
    for s in [
        &phone.p256dh()[..],
        &phone.p256dh()[1..33],
        &phone.auth[..],
        &code[..],
        &handles[0][..],
        &handles[1][..],
        &forged[..],
        &rcap[..],
        &wcap[..],
    ] {
        secrets.extend(forms(s));
    }
    secrets.extend(forms(&handles[0][33..65]));
    for s in &secrets {
        assert!(!log.contains(s.as_str()), "the log names {s:?}:\n{log}");
    }
}
