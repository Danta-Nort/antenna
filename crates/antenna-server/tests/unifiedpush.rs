// SPDX-License-Identifier: AGPL-3.0-only
//! The `push` role's UnifiedPush platform (MAILBOX §6.3–§6.5, D-169) against a fake push server over HTTP/1.1 on
//! loopback (the debug-only test switch): a phone proves its endpoint with the code of an RFC 8291 encrypted push its
//! keys decrypt, gets handles, and a mailbox that keeps one wakes it with one encrypted byte and the headers of §6.4,
//! nothing else; an endpoint the distributor calls gone takes the target off the mailbox; wakes of one endpoint are
//! merged as an iPhone's are; an endpoint on this host's own networks is refused before anything is posted.

mod common;

use std::sync::Arc;
use std::time::Duration;

use antenna_server::limits::ManualClock;
use antenna_server::push::{self, up};
use antenna_server::{Config, Server, pow};
use ciborium::Value;
use common::up::{Device, FakeUp};
use common::{T0, b, call, caps, create_body, create_req, enc, get, get_u, map, post, u};
use hyper::Method;

const APP: &str = "com.example.antenna";

struct Setup {
    server: Server,
    fake: FakeUp,
}

/// A gateway serving UnifiedPush with these options (or nothing), its keys in memory.
async fn gateway(up: Option<up::Options>) -> Server {
    Server::start(Config {
        clock: Arc::new(ManualClock::new(T0)),
        push: Some(push::Options {
            apns: None,
            up,
            apps: vec![APP.into()],
        }),
        ..Config::default()
    })
    .await
    .expect("start")
}

async fn start() -> Setup {
    let fake = FakeUp::start().await;
    let server = gateway(Some(up::Options {
        test_loopback_http: true,
    }))
    .await;
    Setup { server, fake }
}

fn keys(d: &Device) -> Value {
    map(vec![("p256dh", b(&d.p256dh())), ("auth", b(&d.auth))])
}

async fn push_post(addr: std::net::SocketAddr, op: &str, v: &Value) -> common::Reply {
    call(addr, Method::POST, &format!("/push/v1/{op}"), enc(v)).await
}

/// `verify` with a solved proof of work for the endpoint `t` and the device's keys.
async fn verify(addr: std::net::SocketAddr, t: &str, d: &Device) -> common::Reply {
    let info = call(addr, Method::GET, "/push/v1/info", vec![])
        .await
        .value();
    let p = get(&info, "pow").expect("pow").clone();
    let ch = match get(&p, "challenge") {
        Some(Value::Bytes(c)) => <[u8; 32]>::try_from(c.as_slice()).expect("32 bytes"),
        other => panic!("challenge: {other:?}"),
    };
    let r: [u8; 16] = rand::random();
    let body = enc(&map(vec![
        ("v", u(1)),
        ("p", Value::Text("up".into())),
        ("t", Value::Text(t.into())),
        ("k", keys(d)),
        ("app", Value::Text(APP.into())),
        ("r", b(&r)),
    ]));
    let nonce = pow::solve(&ch, &body, get_u(&p, "bits") as u32);
    let req = map(vec![
        ("req", b(&body)),
        ("pow", map(vec![("challenge", b(&ch)), ("nonce", u(nonce))])),
    ]);
    push_post(addr, "verify", &req).await
}

fn handles_req(t: &str, d: &Device, code: &[u8], count: u64) -> Value {
    map(vec![
        ("v", u(1)),
        ("p", Value::Text("up".into())),
        ("t", Value::Text(t.into())),
        ("k", keys(d)),
        ("app", Value::Text(APP.into())),
        ("code", b(code)),
        ("count", u(count)),
    ])
}

fn handles_of(reply: &common::Reply) -> Vec<Vec<u8>> {
    assert_eq!(reply.status, 200, "handles: {:?}", reply.value());
    match get(&reply.value(), "handles") {
        Some(Value::Array(a)) => a
            .iter()
            .map(|h| match h {
                Value::Bytes(x) => x.clone(),
                other => panic!("handle: {other:?}"),
            })
            .collect(),
        other => panic!("handles: {other:?}"),
    }
}

/// The whole registration of a phone: verify, the code from its push (decrypted with its keys), `count` handles.
async fn register(s: &Setup, name: &str, d: &Device, count: u64) -> Vec<Vec<u8>> {
    let t = s.fake.endpoint(name);
    let before = s.fake.pushes().len();
    let r = verify(s.server.addr(), &t, d).await;
    assert_eq!(r.status, 200, "verify: {:?}", r.value());
    let pushed = s.fake.wait_for(before + 1, Duration::from_secs(5)).await;
    let p = pushed.last().expect("the code push");
    let code = d
        .decrypt(&p.body)
        .expect("the code push decrypts with the app's keys");
    assert_eq!(code.len(), 16, "the code is the whole plaintext");
    handles_of(
        &push_post(
            s.server.addr(),
            "handles",
            &handles_req(&t, d, &code, count),
        )
        .await,
    )
}

/// A mailbox whose push target is `handle` at `gateway`.
async fn box_with_target(
    addr: std::net::SocketAddr,
    seed: u8,
    gateway: &str,
    handle: &[u8],
) -> ([u8; 32], [u8; 32]) {
    let (rcap, wcap) = caps(seed);
    let target = map(vec![
        ("gateway", Value::Text(gateway.into())),
        ("handle", b(handle)),
    ]);
    let req = create_req(addr, &create_body(&rcap, &wcap, vec![("push", target)])).await;
    let r = post(addr, "create", &req).await;
    assert_eq!(r.status, 200, "create: {:?}", r.value());
    (rcap, wcap)
}

fn put(wcap: &[u8], notify: bool) -> Value {
    map(vec![
        ("v", u(1)),
        ("wcap", b(wcap)),
        ("blob", b(b"an end-to-end encrypted blob")),
        ("notify", Value::Bool(notify)),
    ])
}

/// The headers a push may carry: §6.4's, the body's own, and what HTTP/1.1 itself needs. Nothing about the device,
/// the mailbox or the gateway.
const HEADERS: [&str; 8] = [
    "ttl",
    "urgency",
    "topic",
    "content-encoding",
    "content-type",
    "content-length",
    "host",
    "accept",
];

#[tokio::test]
async fn a_phone_registers_its_endpoint_and_a_message_wakes_it_with_one_encrypted_byte() {
    let s = start().await;
    let a = s.server.addr();
    let info = call(a, Method::GET, "/push/v1/info", vec![]).await.value();
    assert_eq!(
        format!("{:?}", get(&info, "platforms")),
        format!("{:?}", Some(Value::Array(vec![Value::Text("up".into())])))
    );

    let phone = Device::new();
    let handles = register(&s, "upPhone1", &phone, 2).await;
    assert_eq!(handles.len(), 2);
    let code_push = &s.fake.pushes()[0];
    assert_eq!(code_push.path, "/upPhone1?up=1");
    assert_eq!(code_push.header("topic"), Some("v"));
    assert_eq!(code_push.header("content-encoding"), Some("aes128gcm"));
    // Only the app's keys open it
    assert!(Device::new().decrypt(&code_push.body).is_none());

    let (_, wcap) = box_with_target(a, 1, &s.server.url(), &handles[0]).await;
    // A receipt or an announcement does not wake (§6.4)
    assert_eq!(post(a, "put", &put(&wcap, false)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(s.fake.pushes().len(), 1);
    assert_eq!(post(a, "put", &put(&wcap, true)).await.status, 200);
    let pushed = s.fake.wait_for(2, Duration::from_secs(5)).await;
    let wake = pushed.get(1).expect("a wake");
    assert_eq!(wake.path, "/upPhone1?up=1");
    assert_eq!(
        phone.decrypt(&wake.body),
        Some(vec![0x01]),
        "one byte, 0x01"
    );
    assert_eq!(wake.header("ttl"), Some("86400"));
    assert_eq!(wake.header("urgency"), Some("high"));
    assert_eq!(wake.header("topic"), Some("m"));
    assert_eq!(wake.header("content-encoding"), Some("aes128gcm"));
    assert_eq!(
        wake.header("content-type"),
        Some("application/octet-stream")
    );
    for (name, _) in &wake.headers {
        assert!(HEADERS.contains(&name.as_str()), "unexpected header {name}");
    }
    // RFC 8188's header (salt, record size, the gateway's one-time key), one record of 1 byte, its delimiter and tag:
    // nothing but the ciphertext of the constant
    assert_eq!(wake.body.len(), 16 + 4 + 1 + 65 + 1 + 1 + 16);
    // A fresh ephemeral key and salt every time: two wakes share no bytes an observer could link beyond the record size
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(post(a, "put", &put(&wcap, true)).await.status, 200);
    let pushed = s.fake.wait_for(3, Duration::from_secs(5)).await;
    assert_ne!(pushed[1].body[..16], pushed[2].body[..16], "a fresh salt");
    assert_ne!(
        pushed[1].body[21..86],
        pushed[2].body[21..86],
        "a fresh key"
    );
    assert_eq!(phone.decrypt(&pushed[2].body), Some(vec![0x01]));
}

#[tokio::test]
async fn an_endpoint_the_distributor_calls_gone_takes_the_target_off_the_mailbox() {
    let s = start().await;
    let a = s.server.addr();
    let phone = Device::new();
    let handles = register(&s, "upGone", &phone, 1).await;
    let (rcap, wcap) = box_with_target(a, 6, &s.server.url(), &handles[0]).await;
    s.fake.set_gone("upGone");
    assert_eq!(post(a, "put", &put(&wcap, true)).await.status, 200);
    assert_eq!(s.fake.wait_for(2, Duration::from_secs(5)).await.len(), 2);
    // After the 2 s of the first wake, another message posts nothing: the target is gone from the mailbox
    tokio::time::sleep(push::COLLAPSE + Duration::from_millis(300)).await;
    assert_eq!(post(a, "put", &put(&wcap, true)).await.status, 200);
    tokio::time::sleep(push::COLLAPSE + Duration::from_millis(500)).await;
    assert_eq!(s.fake.pushes().len(), 2, "no push after gone");
    let got = post(a, "get", &common::get_req(&rcap, 0)).await;
    assert_eq!(common::items(&got).expect("items").len(), 2);
    // A registration of the gone endpoint is told so
    let r = verify(a, &s.fake.endpoint("upGone"), &phone).await;
    assert_eq!((r.status, r.error()), (410, "gone".into()));
}

#[tokio::test]
async fn wakes_of_one_endpoint_are_merged_per_device() {
    let s = start().await;
    let a = s.server.addr();
    let phone = Device::new();
    let handles = register(&s, "upMerge", &phone, 2).await;
    let (_, w1) = box_with_target(a, 71, &s.server.url(), &handles[0]).await;
    let (_, w2) = box_with_target(a, 72, &s.server.url(), &handles[1]).await;
    // Two mailboxes of one phone within 2 s: one push now, the merged one when the 2 s are over
    assert_eq!(post(a, "put", &put(&w1, true)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(post(a, "put", &put(&w2, true)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(s.fake.pushes().len(), 2, "the code push and one wake");
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(s.fake.pushes().len(), 3, "the merged wake followed");
    assert!(
        s.fake.pushes()[1..]
            .iter()
            .all(|p| phone.decrypt(&p.body) == Some(vec![0x01]))
    );
}

/// Negative controls (seen failing): `up::is_public` answering true for every address (the private and loopback
/// endpoints are posted to or fail as network errors, not refused); the test switch honored without being set.
#[tokio::test]
async fn an_endpoint_on_this_hosts_networks_is_refused_before_anything_is_posted() {
    let fake = FakeUp::start().await;
    // The test switch off, as in every release build
    let server = gateway(Some(up::Options::default())).await;
    let a = server.addr();
    let phone = Device::new();
    let port = fake.addr.port();
    for t in [
        fake.endpoint("upLoop"),
        format!("https://127.0.0.1:{port}/up"),
        "https://127.0.0.1/up".into(),
        "https://10.1.2.3/up".into(),
        "https://192.168.0.10/up".into(),
        "https://169.254.169.254/latest/meta-data".into(),
        "https://100.100.100.100/up".into(),
        "https://[::1]/up".into(),
        "https://[::ffff:127.0.0.1]/up".into(),
        "https://[fd00::1]/up".into(),
        "https://0x7f.1/up".into(),
        // A name that resolves to this host: refused by the resolver, before the post
        "https://localhost/up".into(),
        "https://ntfy.example.com:8443/up".into(),
    ] {
        let r = verify(a, &t, &phone).await;
        assert_eq!((r.status, r.error()), (400, "bad_request".into()), "{t}");
        // Nor are handles sealed for it: refused by its text, or (a name) for want of the code only `verify` sends
        let r = push_post(a, "handles", &handles_req(&t, &phone, &[0u8; 16], 1)).await;
        let expected = if t.contains("localhost") { 403 } else { 400 };
        assert_eq!(r.status, expected, "{t}");
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(fake.pushes().is_empty(), "nothing was posted");
}

#[tokio::test]
async fn a_gateway_without_unifiedpush_neither_lists_nor_serves_it() {
    let server = gateway(None).await;
    let a = server.addr();
    let info = call(a, Method::GET, "/push/v1/info", vec![]).await.value();
    assert!(!format!("{:?}", get(&info, "platforms")).contains("up"));
    let phone = Device::new();
    let r = verify(a, "https://ntfy.example.com/upX?up=1", &phone).await;
    assert_eq!((r.status, r.error()), (400, "bad_request".into()));
}
