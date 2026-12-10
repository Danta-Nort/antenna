// SPDX-License-Identifier: AGPL-3.0-only
//! Wakes through the push role, stage M3 of `docs/MAILBOX.md` (D-163; experimental): two real `antennad`, the server
//! with the `mailbox` and `push` roles in the test process on loopback, and a fake APNs over HTTP/2 (the one of
//! antenna-server's tests). The daemons reach the server over plain HTTP only because of the debug-only
//! `--test-mailbox-http`.
//!
//! What is checked: a node registers its device token (`push_register`), the code comes in a push, the node passes it
//! on (`push_code`) and every one of its mailboxes gets its own push target; a text written to it while it sleeps wakes
//! it with the constant payload, an announcement does not (the sender's `notify`); the woken node reads its mailbox at
//! once with `mailbox_fetch`; another gateway than its own server needs the password; `push_off` removes the targets.
//! The same for an Android phone without Google services through UnifiedPush (D-169): its endpoint and Web Push keys
//! registered, the code and the wake encrypted for those keys (a fake push server over HTTP/1.1 on loopback, behind
//! the gateway's debug-only test switch). A call (D-209): a phone that registered its PushKit VoIP token is rung with a
//! VoIP push by a contact whose call would ring there, and woken as for a message by one whose call would not (limited)
//! and by the call's end.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

#[path = "../../antenna-server/tests/common/apns.rs"]
#[allow(dead_code, reason = "the server's tests use more of the fake")]
mod apns;

#[path = "../../antenna-server/tests/common/up.rs"]
#[allow(dead_code, reason = "the server's tests use more of the fake")]
mod up;

use std::time::{Duration, Instant};

use common::*;
use serde_json::{Value, json};

const APP: &str = "com.example.antenna";

/// The server with the push role (APNs and UnifiedPush), the fake APNs and the fake UnifiedPush server, on one thread
/// and runtime; its store on disk, so the test can count the blobs and read the push targets.
struct PushServer {
    url: String,
    dir: tempfile::TempDir,
    pushes: std::sync::Arc<std::sync::Mutex<Vec<apns::Pushed>>>,
    up_pushes: std::sync::Arc<std::sync::Mutex<Vec<up::Pushed>>>,
    up_addr: std::net::SocketAddr,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl PushServer {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().join("data");
        let (key, public) = apns::key_file(dir.path());
        let (tx, rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
        let pushes = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let seen = pushes.clone();
        let up_pushes = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let up_seen = up_pushes.clone();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let fake = apns::FakeApns::start(public).await;
                let fake_up = up::FakeUp::start().await;
                let cfg = antenna_server::Config {
                    listen: "127.0.0.1:0".parse().unwrap(),
                    data_dir: Some(data),
                    push: Some(antenna_server::push::Options {
                        apns: Some(antenna_server::push::apns::Options {
                            key_file: key,
                            key_id: apns::KEY_ID.into(),
                            team_id: apns::TEAM_ID.into(),
                            production: fake.url(),
                            sandbox: fake.url(),
                        }),
                        up: Some(antenna_server::push::up::Options {
                            test_loopback_http: true,
                        }),
                        apps: vec![APP.into()],
                    }),
                    ..Default::default()
                };
                let server = antenna_server::Server::start(cfg).await.unwrap();
                tx.send((server.addr(), fake_up.addr)).unwrap();
                // The fakes' pushes, mirrored for the test's thread until the server stops
                loop {
                    *seen.lock().unwrap() = fake.pushes();
                    *up_seen.lock().unwrap() = fake_up.pushes();
                    if stop_rx.try_recv().is_ok() {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                server.shutdown().await;
            });
        });
        let (addr, up_addr) = rx.recv_timeout(Duration::from_secs(20)).expect("server");
        Self {
            url: format!("http://{addr}/"),
            dir,
            pushes,
            up_pushes,
            up_addr,
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }

    fn pushes(&self) -> Vec<apns::Pushed> {
        self.pushes.lock().unwrap().clone()
    }

    fn up_pushes(&self) -> Vec<up::Pushed> {
        self.up_pushes.lock().unwrap().clone()
    }

    /// The mailboxes on the server with a push target, and the blobs it holds.
    fn store(&self) -> (usize, usize) {
        let c = rusqlite::Connection::open_with_flags(
            self.dir
                .path()
                .join("data")
                .join(antenna_server::STORE_FILE),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .unwrap();
        let n = |q: &str| c.query_row(q, [], |r| r.get::<_, i64>(0)).unwrap() as usize;
        (
            n("SELECT count(*) FROM mailbox WHERE push_handle IS NOT NULL"),
            n("SELECT count(*) FROM blob"),
        )
    }
}

impl Drop for PushServer {
    fn drop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

fn node(root: &std::path::Path, name: &str) -> Node {
    let mut n = Node::new(root, name, Net::Local);
    n.extra_args = vec!["--test-mailbox-http".into()];
    n.start();
    n.init();
    n
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// One owner request on a raw `x-control/8` connection with a held session: the final line.
fn raw_owner(n: &Node, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/8", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}\n{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    panic!("no reply");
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

fn status(n: &Node, contact: &str, text: &str) -> String {
    n.json(&["history", contact, "--limit", "500"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["direction"] == "out" && m["text"] == text)
        .map(|m| m["status"].as_str().unwrap_or_default().to_string())
        .unwrap_or_default()
}

/// Negative controls (seen failing): the sender's `notify` true for every kind (the announcement wakes bob); the
/// node putting no target on its mailboxes (no wake at all).
#[test]
fn a_sleeping_node_is_woken_for_a_message_with_no_content_and_reads_its_mailbox_at_once() {
    let root = tempfile::tempdir().unwrap();
    let server = PushServer::start();
    let mut alice = node(root.path(), "alice");
    let mut bob = node(root.path(), "bob");
    alice.owner_json(&["mailbox", "on", "--server", &server.url]);
    bob.owner_json(&["mailbox", "on", "--server", &server.url]);
    pair(&alice, &bob, 3);

    // bob registers as a phone does: the token, then the code from the push
    let token = "5ca1ab1e".repeat(8);
    let r = raw_owner(
        &bob,
        json!({"cmd": "push_register", "platform": "apns", "token": token, "app": APP}),
    );
    assert_eq!(r["ok"]["push"]["state"], "verifying", "{r}");
    assert_eq!(
        r["ok"]["push"]["gateway"], server.url,
        "the gateway is bob's own mailbox server: {r}"
    );
    wait_until("the code push", T, || !server.pushes().is_empty());
    let first = server.pushes()[0].clone();
    assert_eq!(first.token, token);
    assert!(first.token_ok);
    let code = data_encoding::BASE64URL_NOPAD.encode(&first.code().expect("a code"));
    let r = raw_owner(&bob, json!({"cmd": "push_code", "code": code}));
    assert_eq!(r["ok"]["push"]["state"], "on", "{r}");
    assert!(r["ok"]["push"]["boxes"].as_u64() >= Some(1), "{r}");
    assert_eq!(r["ok"]["push"]["waiting"], 0, "{r}");
    // The same registration again (the app does it at every start) asks for no new code
    let r = raw_owner(
        &bob,
        json!({"cmd": "push_register", "platform": "apns", "token": token, "app": APP}),
    );
    assert_eq!(r["ok"]["push"]["state"], "on", "{r}");
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(server.pushes().len(), 1, "no second code");
    let (targets, _) = server.store();
    assert!(
        targets >= 1,
        "bob's mailbox has a push target on the server"
    );
    // The status never carries the token or a code
    let st = raw_owner(&bob, json!({"cmd": "mailbox_status"})).to_string();
    assert!(!st.contains(&token) && !st.contains(&code), "{st}");

    // bob's phone sleeps; alice writes; the server wakes bob's device with the constant payload
    bob.stop();
    alice.json(&["send", "bob", "dinner at eight?", "--wait", "0"]);
    wait_until("alice's copy in bob's mailbox", T, || {
        status(&alice, "bob", "dinner at eight?") == "in_mailbox"
    });
    wait_until("the wake", T, || server.pushes().len() >= 2);
    let wake = server.pushes()[1].clone();
    assert_eq!(wake.token, token);
    assert_eq!(
        wake.body,
        r#"{"aps":{"alert":{"loc-key":"NEW_MESSAGE"},"mutable-content":1}}"#
    );
    assert_eq!(
        (wake.push_type.as_str(), wake.collapse.as_str()),
        ("alert", "m")
    );

    // An announcement (alice's new epoch) goes into bob's mailbox without waking him (§6.4)
    let (_, blobs) = server.store();
    std::thread::sleep(Duration::from_millis(2200));
    alice.json(&["mailbox", "rotate", "bob"]);
    wait_until("alice's announcement in bob's mailbox", T, || {
        server.store().1 > blobs
    });
    std::thread::sleep(Duration::from_millis(2500));
    assert_eq!(server.pushes().len(), 2, "the announcement woke nobody");

    // Woken, the app opens: one read and the message is there
    alice.stop();
    bob.start();
    bob.unlock();
    let f = raw_owner(&bob, json!({"cmd": "mailbox_fetch", "timeout_ms": 20000}));
    assert_eq!(f["ok"]["type"], "mailbox_fetch", "{f}");
    assert_eq!(f["ok"]["done"], true, "{f}");
    assert!(texts(&bob, "alice").contains(&"dinner at eight?".to_string()));
    let cli = bob.json(&["mailbox", "fetch"]);
    assert_eq!(cli["done"], true, "{cli}");

    // Another gateway than bob's own server learns the token: the password, every time
    let r = raw_owner(
        &bob,
        json!({"cmd": "push_register", "platform": "apns", "token": token, "app": APP,
               "gateway": "https://push.example.com/"}),
    );
    assert!(r.get("err").is_some(), "{r}");

    // Off: the targets are removed from the server and the registration is forgotten
    let r = raw_owner(&bob, json!({"cmd": "push_off"}));
    assert!(r["ok"].get("push").is_none(), "{r}");
    assert_eq!(server.store().0, 0, "no push target left on the server");
}

/// An Android phone (D-168, D-169): the endpoint and the Web Push keys go to the gateway, the verification code and
/// the wake arrive encrypted to those keys, and the woken node reads its mailbox.
#[test]
fn an_android_phone_without_google_is_woken_through_unifiedpush_and_reads_its_mailbox() {
    use data_encoding::BASE64URL_NOPAD as B64;
    let root = tempfile::tempdir().unwrap();
    let server = PushServer::start();
    let mut alice = node(root.path(), "alice");
    let mut bob = node(root.path(), "bob");
    alice.owner_json(&["mailbox", "on", "--server", &server.url]);
    bob.owner_json(&["mailbox", "on", "--server", &server.url]);
    pair(&alice, &bob, 3);

    // bob's app got an endpoint from its distributor and made its Web Push keys
    let phone = up::Device::new();
    let endpoint = format!("http://{}/upBobPhone?up=1", server.up_addr);
    let keys = json!({"p256dh": B64.encode(&phone.p256dh()), "auth": B64.encode(&phone.auth)});
    let register = json!({"cmd": "push_register", "platform": "up", "token": endpoint, "app": APP, "keys": keys});
    // Keys are required for UnifiedPush and refused for APNs
    let r = raw_owner(
        &bob,
        json!({"cmd": "push_register", "platform": "up", "token": endpoint, "app": APP}),
    );
    assert!(r.get("err").is_some(), "{r}");
    let r = raw_owner(
        &bob,
        json!({"cmd": "push_register", "platform": "apns", "token": "ab".repeat(32), "app": APP, "keys": keys}),
    );
    assert!(r.get("err").is_some(), "{r}");
    assert!(server.up_pushes().is_empty() && server.pushes().is_empty());

    let r = raw_owner(&bob, register.clone());
    assert_eq!(r["ok"]["push"]["state"], "verifying", "{r}");
    assert_eq!(r["ok"]["push"]["platform"], "up", "{r}");
    wait_until("the code push", T, || !server.up_pushes().is_empty());
    let first = server.up_pushes()[0].clone();
    assert_eq!(first.path, "/upBobPhone?up=1");
    let code = phone
        .decrypt(&first.body)
        .expect("the code decrypts with the app's keys");
    assert_eq!(code.len(), 16);
    let r = raw_owner(&bob, json!({"cmd": "push_code", "code": B64.encode(&code)}));
    assert_eq!(r["ok"]["push"]["state"], "on", "{r}");
    assert!(r["ok"]["push"]["boxes"].as_u64() >= Some(1), "{r}");
    // The same registration again asks for no new code
    let r = raw_owner(&bob, register.clone());
    assert_eq!(r["ok"]["push"]["state"], "on", "{r}");
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(server.up_pushes().len(), 1, "no second code");
    assert!(server.store().0 >= 1, "bob's mailbox has a push target");
    // The status never carries the endpoint, the keys or the code
    let st = raw_owner(&bob, json!({"cmd": "mailbox_status"})).to_string();
    for secret in [
        endpoint.clone(),
        "upBobPhone".to_string(),
        B64.encode(&phone.auth),
        B64.encode(&phone.p256dh()),
        B64.encode(&code),
    ] {
        assert!(!st.contains(&secret), "{st}");
    }

    // bob's phone sleeps; alice writes; the gateway posts one encrypted byte to bob's endpoint
    bob.stop();
    alice.json(&["send", "bob", "the train is late", "--wait", "0"]);
    wait_until("alice's copy in bob's mailbox", T, || {
        status(&alice, "bob", "the train is late") == "in_mailbox"
    });
    wait_until("the wake", T, || server.up_pushes().len() >= 2);
    let wake = server.up_pushes()[1].clone();
    assert_eq!(wake.path, "/upBobPhone?up=1");
    assert_eq!(phone.decrypt(&wake.body), Some(vec![0x01]));
    assert_eq!(
        (
            wake.header("ttl"),
            wake.header("urgency"),
            wake.header("topic")
        ),
        (Some("86400"), Some("high"), Some("m"))
    );
    assert!(server.pushes().is_empty(), "nothing went to Apple");

    // Woken, the app reads at once
    alice.stop();
    bob.start();
    bob.unlock();
    let f = raw_owner(&bob, json!({"cmd": "mailbox_fetch", "timeout_ms": 20000}));
    assert_eq!(f["ok"]["done"], true, "{f}");
    assert!(texts(&bob, "alice").contains(&"the train is late".to_string()));

    let r = raw_owner(&bob, json!({"cmd": "push_off"}));
    assert!(r["ok"].get("push").is_none(), "{r}");
    assert_eq!(server.store().0, 0, "no push target left on the server");
}

const SDP: &str = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n\
a=fingerprint:sha-256 AB:CD:EF:01\r\n\
a=candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 192.0.2.10 rport 50000\r\n";

/// The pushes of one kind to one token.
fn pushes_to(server: &PushServer, push_type: &str, token: &str) -> Vec<apns::Pushed> {
    server
        .pushes()
        .into_iter()
        .filter(|p| p.push_type == push_type && p.token == token)
        .collect()
}

/// D-209. Negative controls (seen failing): `rings_here` true for every contact (carol's call, limited, became a VoIP
/// push); the sender's `call` always false (alice's call woke the phone with an alert push only).
#[test]
fn a_call_to_a_sleeping_phone_rings_with_a_voip_push_only_from_a_contact_who_may_ring() {
    let root = tempfile::tempdir().unwrap();
    let server = PushServer::start();
    let mut alice = node(root.path(), "alice");
    let mut bob = node(root.path(), "bob");
    let mut carol = node(root.path(), "carol");
    for n in [&alice, &bob, &carol] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&alice, &bob, 3);
    pair(&carol, &bob, 3);
    // bob lets carol write but not call (limited): her call never rings, so it must never be a VoIP push
    bob.json(&["close", "carol", "limited"]);

    // bob's phone: the APNs token with its code, and its PushKit token
    let token = "a1e47".repeat(12) + "0000";
    let voip = "c0ffee".repeat(10) + "0123";
    let reg = json!({"cmd": "push_register", "platform": "apns", "token": token, "app": APP, "voip": voip});
    // A VoIP token is hex, and only for APNs
    let bad = json!({"cmd": "push_register", "platform": "apns", "token": token, "app": APP, "voip": "not hex"});
    assert!(raw_owner(&bob, bad).get("err").is_some());
    let r = raw_owner(&bob, reg.clone());
    assert_eq!(r["ok"]["push"]["state"], "verifying", "{r}");
    wait_until("the code push", T, || !server.pushes().is_empty());
    let code = data_encoding::BASE64URL_NOPAD.encode(&server.pushes()[0].code().expect("a code"));
    assert_eq!(
        server.pushes()[0].token,
        token,
        "the code goes to the APNs token, never the VoIP one"
    );
    let r = raw_owner(&bob, json!({"cmd": "push_code", "code": code}));
    assert_eq!(r["ok"]["push"]["state"], "on", "{r}");
    assert_eq!(r["ok"]["push"]["waiting"], 0, "{r}");
    // The status never carries either token
    let st = raw_owner(&bob, json!({"cmd": "mailbox_status"})).to_string();
    assert!(!st.contains(&token) && !st.contains(&voip), "{st}");
    // Both callers know bob's features (a call needs `call/0`, the ring `call-ring/0`)
    alice.send("bob", "hello");
    carol.send("bob", "hello");
    std::thread::sleep(Duration::from_millis(2500));
    bob.stop();

    // alice calls: her ring wakes bob's phone with a VoIP push, constant, to the VoIP topic
    let r = raw_owner(
        &alice,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    assert_eq!(r["ok"]["phase"], "calling", "{r}");
    let call = r["ok"]["call"].as_str().unwrap().to_string();
    wait_until("the VoIP push", T, || {
        !pushes_to(&server, "voip", &voip).is_empty()
    });
    let ring = pushes_to(&server, "voip", &voip)[0].clone();
    assert_eq!(ring.topic, format!("{APP}.voip"));
    assert_eq!(ring.body, r#"{"aps":{}}"#);
    assert_eq!(ring.priority, "10");
    assert!(ring.token_ok);

    // carol calls (limited at bob's): the usual wake to the APNs token, no VoIP push
    std::thread::sleep(Duration::from_millis(2200));
    let alerts = pushes_to(&server, "alert", &token).len();
    let r = raw_owner(
        &carol,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    assert_eq!(r["ok"]["phase"], "calling", "{r}");
    wait_until("carol's wake", T, || {
        pushes_to(&server, "alert", &token).len() > alerts
    });
    std::thread::sleep(Duration::from_millis(2500));
    assert_eq!(
        pushes_to(&server, "voip", &voip).len(),
        1,
        "a caller who could never ring causes no VoIP push"
    );

    // alice hangs up before bob's phone answered: the end is a plain wake (it must not report a new call)
    let alerts = pushes_to(&server, "alert", &token).len();
    let r = raw_owner(
        &alice,
        json!({"cmd": "call_hangup", "call": call, "reason": "canceled"}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    wait_until("the end's wake", T, || {
        pushes_to(&server, "alert", &token).len() > alerts
    });
    std::thread::sleep(Duration::from_millis(2500));
    assert_eq!(
        pushes_to(&server, "voip", &voip).len(),
        1,
        "the end is no VoIP push"
    );
    assert!(
        server
            .pushes()
            .iter()
            .all(|p| p.token == token || p.token == voip)
    );
    carol.stop();
    alice.stop();
}
