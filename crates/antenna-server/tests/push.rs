// SPDX-License-Identifier: AGPL-3.0-only
//! The `push` role (MAILBOX §6, D-163) against a fake APNs over HTTP/2 on loopback: a device proves its token with the
//! code of a push, gets handles, and a mailbox that keeps one wakes it with the constant payload when the sender asks;
//! a stranger without the code gets no handle; an expired or forged handle wakes nothing; a token Apple calls gone
//! takes the target off the mailbox; wakes are merged per mailbox and per device; a mailbox server elsewhere wakes
//! through `/push/v1/wake` only a gateway its operator listed. A call (D-209) rings a VoIP token sealed into the
//! handle with a VoIP push, apart from the message wakes.

mod common;

use std::sync::Arc;
use std::time::Duration;

use antenna_server::limits::{Limits, ManualClock};
use antenna_server::push::{self, apns};
use antenna_server::{Config, Server, pow};
use ciborium::Value;
use common::apns::{FakeApns, KEY_ID, TEAM_ID, key_file};
use common::{T0, b, call, caps, create_body, create_req, enc, get, get_u, map, post, u};
use hyper::Method;

const APP: &str = "com.example.antenna";

struct Setup {
    server: Server,
    clock: ManualClock,
    apns: FakeApns,
    _dir: tempfile::TempDir,
}

async fn start() -> Setup {
    let dir = tempfile::tempdir().expect("tempdir");
    let (key, public) = key_file(dir.path());
    let apns = FakeApns::start(public).await;
    let clock = ManualClock::new(T0);
    let server = Server::start(Config {
        data_dir: Some(dir.path().join("data")),
        clock: Arc::new(clock.clone()),
        push: Some(push::Options {
            apns: Some(apns::Options {
                key_file: key,
                key_id: KEY_ID.into(),
                team_id: TEAM_ID.into(),
                production: apns.url(),
                sandbox: apns.url(),
            }),
            up: None,
            apps: vec![APP.into()],
        }),
        ..Config::default()
    })
    .await
    .expect("start");
    Setup {
        server,
        clock,
        apns,
        _dir: dir,
    }
}

fn token(n: u8) -> String {
    format!("{n:02x}").repeat(32)
}

async fn push_post(addr: std::net::SocketAddr, op: &str, v: &Value) -> common::Reply {
    call(addr, Method::POST, &format!("/push/v1/{op}"), enc(v)).await
}

/// `verify` with a solved proof of work for `token`.
async fn verify(addr: std::net::SocketAddr, token: &str) -> common::Reply {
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
        ("p", Value::Text("apns".into())),
        ("t", Value::Text(token.into())),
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

fn handles_req(token: &str, code: &[u8], count: u64) -> Value {
    map(vec![
        ("v", u(1)),
        ("p", Value::Text("apns".into())),
        ("t", Value::Text(token.into())),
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

/// The whole registration of a device: verify, the code from its push, `count` handles.
async fn register(s: &Setup, token: &str, count: u64) -> Vec<Vec<u8>> {
    let before = s.apns.pushes().len();
    let r = verify(s.server.addr(), token).await;
    assert_eq!(r.status, 200, "verify: {:?}", r.value());
    let pushed = s.apns.wait_for(before + 1, Duration::from_secs(5)).await;
    let p = pushed.last().expect("the code push");
    assert_eq!(p.token, token);
    let code = p.code().expect("a code in the push");
    handles_of(
        &push_post(
            s.server.addr(),
            "handles",
            &handles_req(token, &code, count),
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

/// A `put` that rings a call (D-209).
fn put_call(wcap: &[u8], notify: bool) -> Value {
    map(vec![
        ("v", u(1)),
        ("wcap", b(wcap)),
        ("blob", b(b"an end-to-end encrypted call ring")),
        ("notify", Value::Bool(notify)),
        ("call", Value::Bool(true)),
    ])
}

/// `count` handles for the device whose code this is, with its VoIP token sealed in (D-209).
async fn voip_handles(
    s: &Setup,
    token: &str,
    voip: &str,
    code: &[u8],
    count: u64,
) -> common::Reply {
    let mut req = handles_req(token, code, count);
    if let Value::Map(m) = &mut req {
        m.push((Value::Text("voip".into()), Value::Text(voip.into())));
    }
    push_post(s.server.addr(), "handles", &req).await
}

/// The code of the device's verification push (the newest one to `token`).
fn code_of(s: &Setup, token: &str) -> [u8; 16] {
    s.apns
        .pushes()
        .iter()
        .rev()
        .find(|p| p.token == token && p.code().is_some())
        .and_then(|p| p.code())
        .expect("a code push")
}

#[tokio::test]
async fn a_device_registers_with_its_code_and_a_message_wakes_it_with_the_constant_payload() {
    let s = start().await;
    let a = s.server.addr();
    let info = call(a, Method::GET, "/mbx/v1/info", vec![]).await.value();
    let roles = format!("{:?}", get(&info, "roles"));
    assert!(roles.contains("push"), "{roles}");
    let gateways = format!("{:?}", get(&info, "gateways"));
    assert!(gateways.contains(&s.server.url()), "{gateways}");

    let t = token(1);
    let handles = register(&s, &t, 2).await;
    assert_eq!(handles.len(), 2);
    assert_ne!(handles[0], handles[1], "every handle has its own salt");
    let code_push = &s.apns.pushes()[0];
    assert!(
        code_push.token_ok,
        "the provider token is ES256 by the configured key"
    );
    assert_eq!(code_push.topic, APP);
    assert_eq!(code_push.collapse, "v");

    let (_, wcap) = box_with_target(a, 1, &s.server.url(), &handles[0]).await;
    // A receipt or an announcement does not wake (§6.4)
    assert_eq!(post(a, "put", &put(&wcap, false)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(s.apns.pushes().len(), 1);
    assert_eq!(post(a, "put", &put(&wcap, true)).await.status, 200);
    let pushed = s.apns.wait_for(2, Duration::from_secs(5)).await;
    let wake = pushed.get(1).expect("a wake");
    assert_eq!(wake.token, t);
    assert_eq!(wake.body, apns::WAKE_BODY);
    assert_eq!(
        wake.body,
        r#"{"aps":{"alert":{"loc-key":"NEW_MESSAGE"},"mutable-content":1}}"#
    );
    assert_eq!(wake.push_type, "alert");
    assert_eq!(wake.collapse, "m");
    assert_eq!(wake.priority, "10");
    assert_eq!(wake.topic, APP);
    assert!(wake.token_ok);
}

#[tokio::test]
async fn someone_elses_token_without_its_code_gets_no_handle() {
    let s = start().await;
    let a = s.server.addr();
    let mine = token(2);
    let victim = token(3);
    // The code of my own token does not open handles for another's
    register(&s, &mine, 1).await;
    let my_code = s.apns.pushes().last().and_then(|p| p.code()).expect("code");
    let r = push_post(a, "handles", &handles_req(&victim, &my_code, 1)).await;
    assert_eq!((r.status, r.error()), (403, "forbidden".into()));
    // Nor does a guess
    let r = push_post(a, "handles", &handles_req(&victim, &[0u8; 16], 1)).await;
    assert_eq!((r.status, r.error()), (403, "forbidden".into()));
    // Verify without a proof of work is refused before anything is pushed
    let n = s.apns.pushes().len();
    let body = enc(&map(vec![
        ("v", u(1)),
        ("p", Value::Text("apns".into())),
        ("t", Value::Text(victim.clone())),
        ("app", Value::Text(APP.into())),
    ]));
    let r = push_post(a, "verify", &map(vec![("req", b(&body))])).await;
    assert_eq!((r.status, r.error()), (403, "pow_required".into()));
    // An app this gateway does not serve
    let other = map(vec![
        ("v", u(1)),
        ("p", Value::Text("apns".into())),
        ("t", Value::Text(mine.clone())),
        ("app", Value::Text("com.example.other".into())),
        ("code", b(&my_code)),
        ("count", u(1)),
    ]);
    assert_eq!(push_post(a, "handles", &other).await.status, 400);
    assert_eq!(s.apns.pushes().len(), n, "nothing pushed to the victim");
    // The code is valid on its day and the next, then refused
    s.clock.advance(86_400);
    assert_eq!(
        push_post(a, "handles", &handles_req(&mine, &my_code, 1))
            .await
            .status,
        200
    );
    s.clock.advance(86_400);
    let r = push_post(a, "handles", &handles_req(&mine, &my_code, 1)).await;
    assert_eq!((r.status, r.error()), (403, "forbidden".into()));
}

#[tokio::test]
async fn an_expired_or_forged_handle_wakes_nothing() {
    let s = start().await;
    let a = s.server.addr();
    let t = token(4);
    let handles = register(&s, &t, 1).await;
    let wake = |h: &[u8]| map(vec![("v", u(1)), ("handle", b(h))]);
    assert_eq!(push_post(a, "wake", &wake(&handles[0])).await.status, 200);
    assert_eq!(s.apns.wait_for(2, Duration::from_secs(5)).await.len(), 2);

    // Forged: any changed byte, or another gateway's handle, is not this gateway's
    let mut forged = handles[0].clone();
    let last = forged.len() - 1;
    forged[last] ^= 1;
    let r = push_post(a, "wake", &wake(&forged)).await;
    assert_eq!((r.status, r.error()), (404, "unknown".into()));
    let other = start().await;
    let theirs = register(&other, &token(5), 1).await;
    let r = push_post(a, "wake", &wake(&theirs[0])).await;
    assert_eq!((r.status, r.error()), (404, "unknown".into()));

    // Expired: 60 days after it was issued it is gone, and nothing is pushed
    s.clock.advance(60 * 86_400);
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(
        push_post(a, "wake", &wake(&handles[0])).await.status,
        200,
        "still valid on its last day"
    );
    assert_eq!(s.apns.wait_for(3, Duration::from_secs(5)).await.len(), 3);
    s.clock.advance(86_400);
    tokio::time::sleep(push::COLLAPSE).await;
    let r = push_post(a, "wake", &wake(&handles[0])).await;
    assert_eq!((r.status, r.error()), (410, "gone".into()));
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(s.apns.pushes().len(), 3);
}

#[tokio::test]
async fn a_token_apple_calls_gone_takes_the_target_off_the_mailbox() {
    let s = start().await;
    let a = s.server.addr();
    let t = token(6);
    let handles = register(&s, &t, 1).await;
    let (rcap, wcap) = box_with_target(a, 6, &s.server.url(), &handles[0]).await;
    s.apns.set_gone(&t);
    assert_eq!(post(a, "put", &put(&wcap, true)).await.status, 200);
    assert_eq!(s.apns.wait_for(2, Duration::from_secs(5)).await.len(), 2);
    // After the 2 s of the first wake, another message wakes nothing: the target is gone from the mailbox
    tokio::time::sleep(push::COLLAPSE + Duration::from_millis(300)).await;
    assert_eq!(post(a, "put", &put(&wcap, true)).await.status, 200);
    tokio::time::sleep(push::COLLAPSE + Duration::from_millis(500)).await;
    assert_eq!(s.apns.pushes().len(), 2, "no push after gone");
    // The mailbox itself and its blobs stay
    let got = post(a, "get", &common::get_req(&rcap, 0)).await;
    assert_eq!(common::items(&got).expect("items").len(), 2);
}

#[tokio::test]
async fn wakes_are_merged_per_mailbox_and_per_device() {
    let s = start().await;
    let a = s.server.addr();
    let t = token(7);
    let handles = register(&s, &t, 2).await;
    let (_, w1) = box_with_target(a, 71, &s.server.url(), &handles[0]).await;
    let (_, w2) = box_with_target(a, 72, &s.server.url(), &handles[1]).await;
    // A burst into one mailbox: one wake now, one when the 2 s are over
    for _ in 0..5 {
        assert_eq!(post(a, "put", &put(&w1, true)).await.status, 200);
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(s.apns.pushes().len(), 2, "the code push and one wake");
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(s.apns.pushes().len(), 3, "the merged wake followed");
    // Two mailboxes of one device within 2 s: the gateway merges them too
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(post(a, "put", &put(&w1, true)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(post(a, "put", &put(&w2, true)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(s.apns.pushes().len(), 4);
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(s.apns.pushes().len(), 5);
    assert!(
        s.apns.pushes()[1..]
            .iter()
            .all(|p| p.body == apns::WAKE_BODY && p.token == t)
    );
}

#[tokio::test]
async fn a_mailbox_server_elsewhere_wakes_only_through_a_gateway_its_operator_listed() {
    let g = start().await;
    let t = token(8);
    let handles = register(&g, &t, 2).await;
    let gateway = g.server.url();
    // A mailbox-only server that lists this gateway
    let listed = Server::start(Config {
        push_gateways: vec![gateway.clone()],
        ..Config::default()
    })
    .await
    .expect("start");
    let info = call(listed.addr(), Method::GET, "/mbx/v1/info", vec![])
        .await
        .value();
    assert!(format!("{:?}", get(&info, "gateways")).contains(&gateway));
    assert!(!format!("{:?}", get(&info, "roles")).contains("push"));
    let (_, w) = box_with_target(listed.addr(), 81, &gateway, &handles[0]).await;
    assert_eq!(post(listed.addr(), "put", &put(&w, true)).await.status, 200);
    let pushed = g.apns.wait_for(2, Duration::from_secs(5)).await;
    assert_eq!(pushed.len(), 2);
    assert_eq!(pushed[1].body, apns::WAKE_BODY);
    // One that lists another gateway keeps the target and wakes nothing through this one
    let unlisted = Server::start(Config {
        push_gateways: vec!["https://push.example.net/".into()],
        ..Config::default()
    })
    .await
    .expect("start");
    let info = call(unlisted.addr(), Method::GET, "/mbx/v1/info", vec![])
        .await
        .value();
    assert!(!format!("{:?}", get(&info, "gateways")).contains(&gateway));
    let (_, w) = box_with_target(unlisted.addr(), 82, &gateway, &handles[1]).await;
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(
        post(unlisted.addr(), "put", &put(&w, true)).await.status,
        200
    );
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert_eq!(g.apns.pushes().len(), 2);
}

#[tokio::test]
async fn a_server_without_the_push_role_has_no_gateway_api() {
    let (server, _clock) = common::start(Limits::default()).await;
    let r = call(server.addr(), Method::GET, "/push/v1/info", vec![]).await;
    assert_eq!(r.status, 404);
    let r = push_post(
        server.addr(),
        "wake",
        &map(vec![("v", u(1)), ("handle", b(&[1u8; 64]))]),
    )
    .await;
    assert_eq!(r.status, 404);
}

#[tokio::test]
async fn a_call_rings_the_voip_token_with_a_voip_push_and_messages_still_wake_the_alert_token() {
    let s = start().await;
    let a = s.server.addr();
    let info = call(a, Method::GET, "/push/v1/info", vec![]).await.value();
    assert_eq!(get(&info, "voip"), Some(&Value::Bool(true)), "{info:?}");
    let t = token(9);
    let vt = token(0x99);
    // The plain handles of a device, and two that carry its VoIP token beside them
    let plain = register(&s, &t, 1).await;
    let code = code_of(&s, &t);
    let voip = handles_of(&voip_handles(&s, &t, &vt.to_uppercase(), &code, 2).await);
    assert_eq!(voip.len(), 2);
    let before = s.apns.pushes().len();
    let (_, close) = box_with_target(a, 91, &s.server.url(), &voip[0]).await;
    let (_, other) = box_with_target(a, 92, &s.server.url(), &plain[0]).await;

    // A call into a mailbox whose handle carries the VoIP token: a VoIP push to that token, constant, short-lived
    let sent_s = T0;
    assert_eq!(post(a, "put", &put_call(&close, true)).await.status, 200);
    let pushed = s.apns.wait_for(before + 1, Duration::from_secs(5)).await;
    let ring = &pushed[before];
    assert_eq!(ring.token, vt, "the VoIP token, in lower case");
    assert_eq!(ring.push_type, "voip");
    assert_eq!(ring.topic, format!("{APP}.voip"));
    assert_eq!(ring.priority, "10");
    assert_eq!(ring.body, apns::CALL_BODY);
    assert_eq!(ring.body, r#"{"aps":{}}"#);
    assert_eq!(
        ring.collapse, "",
        "no collapse: every VoIP push is a call to report"
    );
    assert!(ring.token_ok);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    assert!(
        ring.expiration > now && ring.expiration <= now + 61,
        "a ring is kept by Apple for a minute at most: {} vs {now} (clock {sent_s})",
        ring.expiration
    );

    // A message right after, into the same mailbox: the usual wake to the alert token, not held back by the call
    assert_eq!(post(a, "put", &put(&close, true)).await.status, 200);
    let pushed = s
        .apns
        .wait_for(before + 2, Duration::from_millis(800))
        .await;
    assert_eq!(
        pushed.len(),
        before + 2,
        "the message is not merged into the call"
    );
    assert_eq!(pushed[before + 1].token, t);
    assert_eq!(pushed[before + 1].push_type, "alert");
    assert_eq!(pushed[before + 1].body, apns::WAKE_BODY);

    // A second call within 2 s is merged into one VoIP push that follows
    assert_eq!(post(a, "put", &put_call(&close, true)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(s.apns.pushes().len(), before + 2);
    let pushed = s
        .apns
        .wait_for(before + 3, push::COLLAPSE + Duration::from_secs(1))
        .await;
    assert_eq!(pushed[before + 2].push_type, "voip");
    assert_eq!(pushed[before + 2].token, vt);

    // A call into a mailbox whose handle has no VoIP token (the device does not ring for that contact): the usual wake
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(post(a, "put", &put_call(&other, true)).await.status, 200);
    let pushed = s.apns.wait_for(before + 4, Duration::from_secs(3)).await;
    assert_eq!(pushed.len(), before + 4);
    assert_eq!(pushed[before + 3].push_type, "alert");
    assert_eq!(pushed[before + 3].token, t);
    assert_eq!(pushed[before + 3].body, apns::WAKE_BODY);

    // `call` without `notify` wakes nothing, as any put without it
    tokio::time::sleep(push::COLLAPSE).await;
    assert_eq!(post(a, "put", &put_call(&close, false)).await.status, 200);
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(s.apns.pushes().len(), before + 4);
}

#[tokio::test]
async fn a_voip_token_is_taken_only_as_hex_for_apns_with_the_device_code() {
    let s = start().await;
    let t = token(10);
    register(&s, &t, 1).await;
    let code = code_of(&s, &t);
    for bad in ["not hex", "abc", ""] {
        let r = voip_handles(&s, &t, bad, &code, 1).await;
        assert_eq!(r.status, 400, "{bad:?}");
    }
    // Without the device's code, no handle whatever the VoIP token
    let r = voip_handles(&s, &t, &token(0xaa), &[0u8; 16], 1).await;
    assert_eq!(r.status, 403);
}

#[tokio::test]
async fn a_mailbox_server_elsewhere_passes_a_call_to_the_gateway() {
    let g = start().await;
    let t = token(11);
    let vt = token(0xbb);
    register(&g, &t, 1).await;
    let code = code_of(&g, &t);
    let voip = handles_of(&voip_handles(&g, &t, &vt, &code, 1).await);
    let before = g.apns.pushes().len();
    let listed = Server::start(Config {
        push_gateways: vec![g.server.url()],
        ..Config::default()
    })
    .await
    .expect("start");
    let (_, w) = box_with_target(listed.addr(), 111, &g.server.url(), &voip[0]).await;
    assert_eq!(
        post(listed.addr(), "put", &put_call(&w, true)).await.status,
        200
    );
    let pushed = g.apns.wait_for(before + 1, Duration::from_secs(5)).await;
    assert_eq!(pushed.len(), before + 1);
    assert_eq!(pushed[before].push_type, "voip");
    assert_eq!(pushed[before].token, vt);
}
