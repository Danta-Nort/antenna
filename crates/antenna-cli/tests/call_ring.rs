// SPDX-License-Identifier: AGPL-3.0-only
//! A call to a phone that sleeps (PROTOCOL §26.9, D-178; experimental): two real `antennad`, the M1 `antenna-server`
//! in the test process on loopback, and the phone's notification extension (`antenna_core::extension::run`) on bob's
//! data folder while bob's daemon is stopped, as iOS runs it while the app is closed.
//!
//! What is checked: alice's call to bob, whose node is away, keeps ringing on alice's side and puts a `call_ring`
//! message into bob's mailbox; the extension makes it a notice that rings by bob's closeness for alice (family: a
//! `ring` with the name below level 3; close: time-sensitive; normal: active, no name below level 3; limited: a
//! silent missed call; blocked: nothing); alice's hang-up sends an `end` that the extension turns into a silent missed
//! call; a call nobody picks up within a minute reaches the phone as one silent missed call; when bob's app opens, the
//! held offer and the candidates sent meanwhile arrive in order, and bob answers.
// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134, WP-4, WP-5).
#![cfg(unix)]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    time::{Duration, Instant},
};

use antenna_core::extension::{self, Glance, Notice, NoticeLevel, Outcome, Preview, Report};
use common::*;
use serde_json::{Value, json};

const SDP: &str = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n\
a=fingerprint:sha-256 AB:CD:EF:01\r\n\
a=candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 192.0.2.10 rport 50000\r\n";

/// The M1 server on its own thread and runtime.
struct MbxServer {
    url: String,
    dir: tempfile::TempDir,
    stop: Option<std::sync::mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().to_path_buf();
        let (tx, rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = std::sync::mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let cfg = antenna_server::Config {
                    listen: "127.0.0.1:0".parse().unwrap(),
                    data_dir: Some(data),
                    ..Default::default()
                };
                let server = antenna_server::Server::start(cfg).await.unwrap();
                tx.send(server.addr()).unwrap();
                let _ = tokio::task::spawn_blocking(move || stop_rx.recv()).await;
                server.shutdown().await;
            });
        });
        let addr = rx
            .recv_timeout(Duration::from_secs(20))
            .expect("mailbox server");
        Self {
            url: format!("http://{addr}/"),
            dir,
            stop: Some(stop_tx),
            thread: Some(thread),
        }
    }

    /// The blobs the server holds.
    fn blobs(&self) -> usize {
        let c = rusqlite::Connection::open_with_flags(
            self.dir.path().join(antenna_server::STORE_FILE),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .unwrap();
        c.query_row("SELECT count(*) FROM blob", [], |r| r.get::<_, i64>(0))
            .unwrap() as usize
    }
}

impl Drop for MbxServer {
    fn drop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

const DEVICE_KEY: [u8; 32] = [0x5a; 32];

/// Fields drop in this order: the daemons stop first, the folders go last.
struct Phone {
    alice: Node,
    bob: Node,
    server: MbxServer,
    _relay: Option<LocalRelay>,
    _root: tempfile::TempDir,
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn mbx_link(n: &Node, contact: &str) -> Value {
    let st = n.json(&["mailbox"]);
    st["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|l| l["contact"] == contact)
        .cloned()
        .unwrap_or_else(|| panic!("{}: no mailbox entry for {contact}: {st}", n.name))
}

/// alice (a computer) and bob (the phone) paired at `trust`, both with their mailbox on the test server; bob keeps
/// alice at `level`; bob's device slot written as the phone app's unlock writes it; bob's daemon stopped, as a phone
/// whose app is closed.
fn phone(trust: u8, level: &str) -> Phone {
    phone_with(trust, level, &[])
}

/// [`phone`] where bob's node first runs with `bob_args` (then without them while it sleeps).
fn phone_with(trust: u8, level: &str, bob_args: &[&str]) -> Phone {
    let mut p = both_open_with(trust, level, bob_args);
    p.bob.stop();
    let ks = antenna_core::keystore::read(&p.bob.dir).unwrap();
    let root_key = antenna_core::keystore::unlock_bytes(&ks, p.bob.password.as_bytes()).unwrap();
    antenna_core::keystore::slots::device_set(&p.bob.dir, &DEVICE_KEY, &root_key, &ks).unwrap();
    p
}

/// alice and bob paired at `trust`, both with their mailbox on the test server, both running; bob keeps alice at
/// `level`. At trust 1–2 both links sleep (MAILBOX §9.5): neither node takes the other's connection.
fn both_open(trust: u8, level: &str) -> Phone {
    both_open_with(trust, level, &[])
}

fn both_open_with(trust: u8, level: &str, bob_args: &[&str]) -> Phone {
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let relay = (trust <= 2).then(LocalRelay::start);
    let net = || match &relay {
        Some(r) => Net::LocalRelay(r.url.clone()),
        None => Net::Local,
    };
    let node = |name: &str, more: &[&str]| {
        let mut n = Node::new(root.path(), name, net());
        // A shorter idle close (D-33), so the links of levels 1–2 fall asleep within the test
        n.extra_args = vec![
            "--test-mailbox-http".into(),
            "--presence-idle-ms".into(),
            "5000".into(),
        ];
        n.extra_args.extend(more.iter().map(|a| a.to_string()));
        n.start();
        n.init();
        n
    };
    let alice = node("alice", &[]);
    let mut bob = node("bob", bob_args);
    for n in [&alice, &bob] {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
    pair(&alice, &bob, trust);
    // A bob that hides `mbx/1` (an older list) is never told alice's mailbox; alice still learns his
    let pairs: Vec<(&Node, &Node)> = if bob_args.contains(&"mbx/1") {
        vec![(&bob, &alice)]
    } else {
        vec![(&alice, &bob), (&bob, &alice)]
    };
    for (x, y) in pairs {
        wait_until(
            &format!("{} to know {}'s epoch", x.name, y.name),
            SETTLE,
            || {
                mbx_link(x, &y.name)["announced"] == true
                    && mbx_link(y, &x.name)["peer_epoch"].as_u64().is_some()
            },
        );
    }
    bob.json(&["close", "alice", level]);
    // alice's node knows bob's features (a call needs `call/0`, the ring `call-ring/0`)
    alice.send("bob", "hello");
    // The next start of bob's node runs as built (an update after an older build, for `bob_args`)
    bob.extra_args.retain(|a| !bob_args.contains(&a.as_str()));
    Phone {
        _root: root,
        _relay: relay,
        server,
        alice,
        bob,
    }
}

fn cfg(bob: &Node) -> extension::Config {
    extension::Config {
        data_dir: bob.dir.clone(),
        device_key: antenna_core::keystore::slots::DeviceKey::new(zeroize::Zeroizing::new(
            DEVICE_KEY,
        )),
        unlock_key: None,
        preview: Preview::Content,
        deadline: Duration::from_secs(20),
        lock_wait: Duration::ZERO,
        http_loopback: true,
        crash_after_first_step: false,
    }
}

fn done(o: Outcome) -> Report {
    match o {
        Outcome::Done(r) => r,
        o => panic!("the extension did not run: {o:?}"),
    }
}

/// One owner request (x-control/7) on a fresh connection with a held session: the final line.
fn owner(n: &Node, req: Value) -> Value {
    let held = n.held_session();
    let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/7", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            drop(held);
            return v;
        }
    }
    panic!("no reply");
}

fn ok(n: &Node, req: Value) -> Value {
    let r = owner(n, req.clone());
    assert!(r.get("ok").is_some(), "{req} → {r}");
    r["ok"].clone()
}

/// The protocol of the window this test stands for; [`Sub`] and [`Ctl`] speak it unless a test says otherwise.
const PROTO: &str = "x-control/7";

/// Owner requests under a session held from before the test acts, as the window's is: each request costs a connection
/// and the request alone, not the password login of [`ok`] (`held_session` for every request), so a latency it
/// measures is the step's own. The daemon answers one request per connection, as for [`owner`].
struct Ctl {
    sock: std::path::PathBuf,
    proto: String,
    held: Held,
}

impl Ctl {
    fn open(n: &Node, proto: &str) -> Self {
        Ctl {
            sock: n.dir.join("antennad.sock"),
            proto: proto.to_string(),
            held: n.held_session(),
        }
    }

    /// The final line of one request.
    fn reply(&self, req: &Value) -> Value {
        let mut s = UnixStream::connect(&self.sock).unwrap();
        let hello =
            json!({"hello": {"proto": self.proto, "role": "owner", "session": self.held.token}});
        writeln!(s, "{hello}").unwrap();
        writeln!(s, "{}", json!({ "req": req })).unwrap();
        for l in BufReader::new(s).lines() {
            let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
            if v.get("ok").is_some() || v.get("err").is_some() {
                return v;
            }
        }
        panic!("no reply to {req}");
    }

    fn ok(&self, req: Value) -> Value {
        let r = self.reply(&req);
        assert!(r.get("ok").is_some(), "{req} → {r}");
        r["ok"].clone()
    }
}

/// An owner subscription, read with a timeout. It is open (the daemon sent `subscribed`) when [`Sub::open`] returns,
/// so no event of what the test does next can be emitted before it, and a call step held for the app (D-201) is
/// released to it.
struct Sub {
    lines: BufReader<UnixStream>,
    /// A line read only in part when a read timed out; the rest comes with the next read.
    part: Vec<u8>,
}

impl Sub {
    fn open(n: &Node) -> Self {
        Self::open_at(n, PROTO)
    }

    fn open_at(n: &Node, proto: &str) -> Self {
        let held = n.held_session();
        let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
        let hello = json!({"hello": {"proto": proto, "role": "owner", "session": held.token}});
        writeln!(s, "{hello}").unwrap();
        writeln!(s, "{}", json!({"req": {"cmd": "subscribe"}})).unwrap();
        std::mem::forget(held);
        let mut sub = Sub {
            lines: BufReader::new(s),
            part: Vec::new(),
        };
        sub.lines
            .get_ref()
            .set_read_timeout(Some(Duration::from_millis(300)))
            .unwrap();
        let t = Instant::now();
        loop {
            assert!(t.elapsed() < T, "{}: no answer to subscribe", n.name);
            match sub.line() {
                Some(v) if v.get("err").is_some() => panic!("{}: subscribe: {v}", n.name),
                // The daemon listens for this connection's events before it says so (`subscribed`)
                Some(v) if v["event"]["kind"] == "subscribed" => return sub,
                _ => {}
            }
        }
    }

    /// The next whole line, or `None` when none came within the read timeout.
    fn line(&mut self) -> Option<Value> {
        match self.lines.read_until(b'\n', &mut self.part) {
            Ok(n) if n > 0 && self.part.ends_with(b"\n") => {
                let v = serde_json::from_slice(&self.part).ok();
                self.part.clear();
                v
            }
            Ok(0) => panic!("the daemon closed the subscription"),
            // A timeout: what was read so far stays in `part`
            _ => None,
        }
    }

    /// The first event of `kind` that `f` accepts within `within`.
    fn wait(&mut self, kind: &str, within: Duration, f: impl Fn(&Value) -> bool) -> Option<Value> {
        let t = Instant::now();
        while t.elapsed() < within {
            if let Some(v) = self.line()
                && v["event"]["kind"] == kind
                && f(&v["event"])
            {
                return Some(v["event"].clone());
            }
        }
        None
    }
}

/// alice calls bob, whose node is away: the call keeps ringing on her side and a message lands in bob's mailbox.
/// Returns the call's id.
fn call_away(p: &Phone) -> String {
    let before = p.server.blobs();
    let r = ok(
        &p.alice,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    assert_eq!(
        r["phase"], "calling",
        "the call rings on, held for bob: {r}"
    );
    // The ring and the offer beside it (D-201)
    wait_until("the call ring and the offer in bob's mailbox", T, || {
        p.server.blobs() >= before + 2
    });
    r["call"].as_str().unwrap().to_string()
}

fn calls_in(r: &Report) -> Vec<&Notice> {
    r.notices
        .iter()
        .filter(|n| matches!(n.glance, Some(Glance::Call(_))))
        .collect()
}

fn ringing(n: &Notice) -> bool {
    matches!(n.glance, Some(Glance::Call(c)) if c.ringing)
}

/// The phone opens the app and runs its node again; the hang-up and the levels need it.
fn wake_bob(p: &mut Phone) {
    p.bob.start();
    p.bob.unlock();
}

/// Negative control (seen failing once): with `hold_call` returning false, `call_start` failed with `network` while
/// bob's node was away, and nothing reached his mailbox.
#[test]
fn a_call_to_a_closed_app_rings_the_phone_and_is_answered_when_the_app_opens() {
    let mut p = phone(3, "normal");
    let call = call_away(&p);
    // A candidate the app trickles while bob is away: held behind the offer
    let cand = json!([{"candidate": "candidate:3 1 udp 41885439 198.51.100.4 49200 typ relay raddr 192.0.2.10 rport 50000", "mid": "0", "index": 0}]);
    ok(
        &p.alice,
        json!({"cmd": "call_ice", "call": call, "candidates": cand, "end": true}),
    );
    let r = done(extension::run(&cfg(&p.bob)));
    let c = calls_in(&r);
    assert_eq!(c.len(), 1, "{r:?}");
    assert!(ringing(c[0]), "{r:?}");
    assert_eq!(c[0].level, NoticeLevel::Active);
    assert_eq!(c[0].title.as_deref(), Some("alice"));
    assert_eq!(c[0].id.as_deref(), Some(call.as_str()));
    // A second run says nothing more
    assert!(
        calls_in(&done(extension::run(&cfg(&p.bob)))).is_empty(),
        "once"
    );
    // The person taps the notification: the app opens, its node is reachable, and the held offer and candidate come
    wake_bob(&mut p);
    let mut sb = Sub::open(&p.bob);
    let mut sa = Sub::open(&p.alice);
    let inc = sb
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "incoming"
        })
        .expect("bob's app rings with alice's offer");
    assert_eq!(inc["contact"], "alice");
    sb.wait("call_signal", T, |e| {
        e["call"] == call.as_str() && e["signal"]["ice"].is_object()
    })
    .expect("the candidate held behind the offer arrives after it");
    let ans = ok(
        &p.bob,
        json!({"cmd": "call_answer", "call": call, "sdp": SDP}),
    );
    assert_eq!(ans["phase"], "answered");
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "answered"
    })
    .expect("alice's call is answered");
}

/// bob's closeness for alice decides how the phone rings (PROTOCOL §26.9, §30.1); alice's hang-up before bob's app
/// opened turns it into a silent missed call. Negative control (seen failing once): with the limited arm of
/// `calls::ring::decide` removed, a limited caller's call rang.
#[test]
fn closeness_decides_how_the_phone_rings_and_a_hang_up_silences_it() {
    let mut p = phone(2, "family");
    // (level, the notice's level, named at trust 2)
    let cases = [
        ("family", Some(NoticeLevel::Ring), true),
        ("close", Some(NoticeLevel::TimeSensitive), true),
        ("normal", Some(NoticeLevel::Active), false),
        ("limited", Some(NoticeLevel::Passive), false),
        ("blocked", None, false),
    ];
    for (i, (level, want, named)) in cases.into_iter().enumerate() {
        if i > 0 {
            wake_bob(&mut p);
            p.bob.json(&["close", "alice", level]);
            p.bob.stop();
        }
        let call = call_away(&p);
        let r = done(extension::run(&cfg(&p.bob)));
        let c = calls_in(&r);
        match want {
            None => {
                assert!(c.is_empty(), "{level}: {r:?}");
                assert_eq!(r.hidden, 1, "{level}: {r:?}");
            }
            Some(want) => {
                assert_eq!(c.len(), 1, "{level}: {r:?}");
                assert_eq!(c[0].level, want, "{level}: {r:?}");
                assert_eq!(ringing(c[0]), level != "limited", "{level}: {r:?}");
                assert_eq!(c[0].title.is_some(), named, "{level}: {r:?}");
            }
        }
        // alice hangs up before bob's app opens: the end reaches the phone and the ringing stops
        let before = p.server.blobs();
        ok(
            &p.alice,
            json!({"cmd": "call_hangup", "call": call, "reason": "canceled"}),
        );
        // The hang-up step and the ring's end (D-201)
        wait_until("the call's end in bob's mailbox", T, || {
            p.server.blobs() >= before + 2
        });
        let r = done(extension::run(&cfg(&p.bob)));
        let c = calls_in(&r);
        if level == "blocked" {
            assert!(c.is_empty(), "{level}: {r:?}");
            continue;
        }
        assert_eq!(c.len(), 1, "{level}: {r:?}");
        assert!(!ringing(c[0]), "{level}: the end does not ring: {r:?}");
        assert_eq!(c[0].level, NoticeLevel::Passive, "{level}: {r:?}");
        assert_eq!(c[0].id.as_deref(), Some(call.as_str()));
    }
}

/// Nobody opens the app: alice's node gives up after a minute and sends the end; the phone, woken only now, shows one
/// silent missed call and no ring (the ring is stale, and the end takes it away).
#[test]
fn a_call_nobody_picks_up_reaches_the_phone_as_one_silent_missed_call() {
    let p = phone(3, "family");
    let call = call_away(&p);
    let before = p.server.blobs();
    wait_until(
        "alice's node to give up and send the end",
        Duration::from_secs(90),
        // The hang-up step and the ring's end (D-201)
        || p.server.blobs() >= before + 2,
    );
    // The ring's moment has passed by the phone's clock too
    std::thread::sleep(Duration::from_secs(2));
    let r = done(extension::run(&cfg(&p.bob)));
    let c = calls_in(&r);
    assert_eq!(c.len(), 1, "{r:?}");
    assert!(!ringing(c[0]), "{r:?}");
    assert_eq!(c[0].level, NoticeLevel::Passive);
    assert_eq!(c[0].id.as_deref(), Some(call.as_str()));
    assert!(
        owner(&p.alice, json!({"cmd": "calls"}))["ok"]["calls"]
            .as_array()
            .unwrap()
            .is_empty(),
        "alice's call is over"
    );
}

/// Both apps open, the contact at the default trust level 2 with the mailboxes on: both links sleep, so neither node
/// takes the other's connection and the offer cannot go directly (the live failure of 2026-12-01). The ring and every
/// step of the call come through the mailboxes (D-201; before it, bob's node dialled alice back and the call kept that
/// connection), and the call is answered. Past the idle time (5 s here) bob's hang-up still reaches alice. Negative
/// control of the D-178 build (seen failing once): with `in_call` taken out of the idle close, the sleep and
/// `refuses_incoming`, the hang-up never reached alice.
#[test]
fn with_both_apps_open_a_call_connects_although_the_links_sleep() {
    let p = both_open(2, "normal");
    // Both links sleep once the hello is delivered
    links_asleep(&p);
    let mut sb = Sub::open(&p.bob);
    let mut sa = Sub::open(&p.alice);
    let r = ok(
        &p.alice,
        json!({"cmd": "call_start", "contact": "bob", "media": "video", "sdp": SDP}),
    );
    assert_eq!(r["phase"], "calling", "{r}");
    let call = r["call"].as_str().unwrap().to_string();
    let inc = sb
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "incoming"
        })
        .expect("bob's open app rings");
    assert_eq!(inc["media"], "video");
    ok(
        &p.bob,
        json!({"cmd": "call_answer", "call": call, "sdp": SDP}),
    );
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "answered"
    })
    .expect("alice's call is answered");
    // The media runs outside the link: the signalling is quiet for longer than the idle time
    std::thread::sleep(Duration::from_secs(9));
    ok(
        &p.bob,
        json!({"cmd": "call_hangup", "call": call, "reason": "ended"}),
    );
    let end = sa
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "ended"
        })
        .expect("bob's hang-up reaches alice");
    assert_eq!(end["reason"], "ended", "{end}");
}

/// alice last heard bob's features when his node was an older build without `call-ring/0`; he updated, and their
/// links sleep (trust 2 with the mailboxes on), so no live exchange told alice. Her call to his closed app still rings
/// through the mailbox and connects when the app opens. Negative control (seen failing once): with
/// `may_ring_through_history` back to `peer_supports_call_ring`, `call_start` failed with `network`.
#[test]
fn a_call_rings_a_contact_whose_features_are_from_before_its_update() {
    let mut p = phone_with(2, "normal", &["--test-hide-feature", "call-ring/0"]);
    let call = call_away(&p);
    let r = done(extension::run(&cfg(&p.bob)));
    let c = calls_in(&r);
    assert_eq!(c.len(), 1, "{r:?}");
    assert!(ringing(c[0]), "{r:?}");
    wake_bob(&mut p);
    let mut sb = Sub::open(&p.bob);
    let mut sa = Sub::open(&p.alice);
    sb.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "incoming"
    })
    .expect("bob's app rings");
    ok(
        &p.bob,
        json!({"cmd": "call_answer", "call": call, "sdp": SDP}),
    );
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "answered"
    })
    .expect("alice's call is answered");
}

fn status_of(n: &Node, contact: &str, text: &str) -> String {
    n.json(&["history", contact, "--limit", "50"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["text"] == text)
        .map(|m| m["status"].as_str().unwrap_or_default().to_string())
        .unwrap_or_default()
}

fn texts_of(n: &Node, contact: &str, text: &str) -> usize {
    n.json(&["history", contact, "--limit", "200"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["text"] == text)
        .count()
}

/// Both apps open at trust 2 with the mailboxes on, the links asleep (the owner's phones on 2026-12-01): how long a
/// text takes to its first tick ("on the server") and to the contact, and how long a call takes to ring there. Each
/// number is the step alone: the windows' connections and subscriptions are open before the clock starts, as the
/// apps' are, so no process start, login or password hash of the test is in it. Prints the numbers (`--nocapture`);
/// the bounds are far above what a loopback run takes and far below a dial's timeout.
#[test]
fn with_sleeping_links_a_text_and_a_call_arrive_within_a_second_or_two() {
    let p = both_open(2, "normal");
    links_asleep(&p);
    // x-control/8+: the first tick is the `in_mailbox` status (CONTROL §37)
    let ca = Ctl::open(&p.alice, "x-control/9");
    let mut sa = Sub::open_at(&p.alice, "x-control/9");
    let mut sb = Sub::open_at(&p.bob, "x-control/9");
    let ticked = |s: &str| matches!(s, "in_mailbox" | "delivered");
    let t = Instant::now();
    let sent = ca.ok(json!({"cmd": "send", "contact": "bob", "text": "tick please", "wait_ms": 0}));
    let id = sent["id"].as_str().unwrap().to_string();
    if !ticked(sent["status"].as_str().unwrap_or_default()) {
        sa.wait("message_status", T, |e| {
            e["id"] == id.as_str() && ticked(e["status"].as_str().unwrap_or_default())
        })
        .expect("alice's first tick");
    }
    let tick = t.elapsed();
    sb.wait("message", T, |e| {
        e["message"]["direction"] == "in" && e["message"]["text"] == "tick please"
    })
    .expect("bob has the text");
    let arrived = t.elapsed();
    let t = Instant::now();
    let r = ca.ok(json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}));
    let started = t.elapsed();
    let call = r["call"].as_str().unwrap().to_string();
    sb.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "incoming"
    })
    .expect("bob's app rings");
    let ring = t.elapsed();
    eprintln!("MEASURE call_start answered in {} ms", started.as_millis());
    eprintln!(
        "MEASURE sleeping links, trust 2, loopback: text to first tick {} ms, text to the contact {} ms, call_start to \
         the contact's ring {} ms",
        tick.as_millis(),
        arrived.as_millis(),
        ring.as_millis()
    );
    assert!(tick < Duration::from_secs(2), "tick took {tick:?}");
    assert!(
        arrived < Duration::from_secs(3),
        "the text took {arrived:?}"
    );
    assert!(ring < Duration::from_secs(3), "the ring took {ring:?}");
}

/// A text sent while the link is not live goes both ways at once (mailbox and direct): the contact shows it once, the
/// mailbox copy is taken off the server, and the sender sees it delivered.
#[test]
fn a_text_that_arrives_both_ways_shows_once() {
    let mut p = both_open(3, "normal");
    // alice's app restarts: no live connection to bob yet
    p.alice.stop();
    p.alice.start();
    p.alice.unlock();
    let before = p.server.blobs();
    p.alice.json(&["send", "bob", "twice?", "--wait", "0"]);
    wait_until("bob to have the text", T, || {
        texts_of(&p.bob, "alice", "twice?") >= 1
    });
    wait_until("alice to see it delivered", T, || {
        status_of(&p.alice, "bob", "twice?") == "delivered"
    });
    wait_until("the mailbox copy to be taken", T, || {
        p.server.blobs() <= before
    });
    std::thread::sleep(Duration::from_secs(2));
    assert_eq!(texts_of(&p.bob, "alice", "twice?"), 1);
}

/// Server first (D-181): bob's app is closed, and alice's feature list for him is from before he turned his mailbox on
/// (no `mbx/1`), as on the maintainer's phones on 2026-12-01, where nothing was ever put. alice's text is in bob's
/// mailbox, with her first tick, within a second or so. Negative control (seen failing once): with
/// `peer_takes_mailbox` back to `peer_supports_mbx`, nothing reached the server.
#[test]
fn a_text_to_a_closed_app_is_on_the_server_at_once() {
    let p = phone_with(2, "normal", &["--test-hide-feature", "mbx/1"]);
    let before = p.server.blobs();
    let t = Instant::now();
    p.alice
        .json(&["send", "bob", "on the server?", "--wait", "0"]);
    wait_until("the copy on the server", Duration::from_secs(10), || {
        p.server.blobs() > before
    });
    let on_server = t.elapsed();
    wait_until("alice's first tick", Duration::from_secs(10), || {
        status_of(&p.alice, "bob", "on the server?") == "in_mailbox"
    });
    let tick = t.elapsed();
    eprintln!(
        "MEASURE contact away, trust 2, loopback: text to the server {} ms, to the first tick {} ms",
        on_server.as_millis(),
        tick.as_millis()
    );
    assert!(on_server < Duration::from_secs(2), "{on_server:?}");
}

/// Server only (D-189): with both apps open and the link connected (trust 3 keeps the connection for presence), a text
/// still goes only through the mailbox, and so does the read receipt that comes back; the sender's node neither dials
/// nor delivers over the link for it. Negative control (seen failing once): with `server_only` returning false, alice's
/// log showed the direct delivery.
#[test]
fn messages_and_receipts_go_only_through_the_mailbox() {
    let p = both_open(3, "normal");
    let alice_log = p.alice.dir.with_extension("log");
    let bob_log = p.bob.dir.with_extension("log");
    let mark = std::fs::read_to_string(&alice_log).unwrap().len();
    let bob_mark = std::fs::read_to_string(&bob_log).unwrap().len();
    let before = p.server.blobs();
    let sent = p.alice.json(&["send", "bob", "server only", "--wait", "0"]);
    let id = sent["id"].as_str().unwrap_or_default().to_string();
    wait_until("bob to have the text", T, || {
        texts_of(&p.bob, "alice", "server only") == 1
    });
    // Bob opens the chat: the read receipt goes back through alice's mailbox too
    let seq = p.bob.json(&["history", "alice", "--limit", "50"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in")
        .map(|m| m["seq"].as_i64().unwrap())
        .max()
        .unwrap();
    ok(
        &p.bob,
        json!({"cmd": "mark_read", "contact": "alice", "up_to_seq": seq, "seen": true}),
    );
    wait_until("alice to see it read", T, || {
        p.alice.json(&["history", "bob", "--limit", "50"])["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["id"] == id.as_str() && m["read_ms"].is_u64())
    });
    assert!(p.server.blobs() >= before, "copies went through the server");
    let log = std::fs::read_to_string(&alice_log).unwrap();
    let after = &log[mark..];
    assert!(
        !after.contains("message(s) directly"),
        "alice delivered over the link: {after}"
    );
    let bob_log = std::fs::read_to_string(&bob_log).unwrap();
    assert!(
        !bob_log[bob_mark..].contains("message(s) directly"),
        "bob's receipt went over the link"
    );
}

/// Lines of `n`'s log written after `mark` bytes.
fn log_since(n: &Node, mark: usize) -> String {
    let log = std::fs::read_to_string(n.dir.with_extension("log")).unwrap();
    log.get(mark..).unwrap_or_default().to_string()
}

fn log_len(n: &Node) -> usize {
    std::fs::read_to_string(n.dir.with_extension("log"))
        .unwrap()
        .len()
}

/// What `n`'s node did, without the test's own requests: the log of a setup that did not settle.
fn node_work(n: &Node) -> String {
    let log = std::fs::read_to_string(n.dir.with_extension("log")).unwrap_or_default();
    let lines: Vec<&str> = log
        .lines()
        .filter(|l| !l.contains("control (owner)") && !l.contains("control (agent)"))
        .collect();
    lines[lines.len().saturating_sub(80)..].join("\n")
}

/// Both links asleep: neither endpoint is up, so no link connection exists either way.
fn both_asleep(p: &Phone) -> bool {
    [(&p.alice, "bob"), (&p.bob, "alice")]
        .iter()
        .all(|(n, c)| mbx_link(n, c)["sleeping"] == true)
}

/// How long a setup may take to settle: generous, since it is only reached when the setup is broken (each wait exits
/// as soon as its state holds). A loaded debug build on the build Mac took 20 s for the epoch exchange alone (the
/// night run of 2026-12-01), two thirds of `T`.
const SETTLE: Duration = Duration::from_secs(120);

/// Waits until both links sleep. A link sleeps only once no `control` message of its side waits in its queue
/// (`reachable_by_mailbox`), and through the mailboxes such a message (the mailbox announcement, bob's `closeness`, a
/// name sent after pairing) leaves the queue only when the contact proves it has it: the contact's next message names
/// it as a parent, or the contact's history summary counts it, which the contact sends after reading this side's
/// messages from its mailbox (D-199). Nobody writes after the setup, so a link can stay awake for good (the night runs
/// of 2026-12-01: alice's link never slept). Each round, while a link is awake, both sides write: the awake side's
/// text makes the contact read and answer with a summary that counts everything before it, and the contact's text
/// names the awake side's latest message. A round waits for the states, not for a fixed time.
fn links_asleep(p: &Phone) {
    let t = Instant::now();
    let mut rounds = 0;
    loop {
        // Idle close (5 s here) and the watcher's tick: a link with nothing queued falls asleep within this
        let quiet = Instant::now();
        while quiet.elapsed() < Duration::from_secs(8) {
            if both_asleep(p) {
                eprintln!(
                    "MEASURE links asleep after {} ms, {rounds} round(s) of writes",
                    t.elapsed().as_millis()
                );
                return;
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        assert!(
            t.elapsed() < SETTLE,
            "both links did not fall asleep: alice {} bob {}\n--- alice ---\n{}\n--- bob ---\n{}",
            mbx_link(&p.alice, "bob"),
            mbx_link(&p.bob, "alice"),
            node_work(&p.alice),
            node_work(&p.bob)
        );
        rounds += 1;
        let (a, b) = (format!("settle a{rounds}"), format!("settle b{rounds}"));
        p.alice.json(&["send", "bob", &a, "--wait", "0"]);
        p.bob.json(&["send", "alice", &b, "--wait", "0"]);
        // Each has the other's text: the summaries and the parents that take the queued messages away are on their way
        wait_until("the settling texts", SETTLE, || {
            texts_of(&p.bob, "alice", &a) == 1 && texts_of(&p.alice, "bob", &b) == 1
        });
    }
}

/// bob's link (the callee's) is asleep: his endpoint is closed, so he takes no connection and makes none.
fn bob_asleep(p: &Phone) -> bool {
    mbx_link(&p.bob, "alice")["sleeping"] == true
}

/// Server only for calls (D-201): both apps open at trust 2 with the mailboxes on, so both links sleep. A whole call
/// (the ring, the answer, candidates both ways, a renegotiation, the hang-up) goes through the mailboxes: neither node
/// dials the other (every link connection starts with a dial), and the callee's endpoint stays closed for the whole
/// call. (The caller's endpoint may wake: its queued `call_ring` is a `control` message, and a link with one queued
/// is not `reachable_by_mailbox`; it takes no connection, since nobody dials.) Prints the step latencies
/// (`--nocapture`). Negative control (seen failing once): with `call_via_mailbox` returning false, the offer waited for
/// a connection and bob's link woke for the ringing call.
#[test]
fn a_call_goes_only_through_the_mailboxes_and_the_links_never_connect() {
    let p = both_open(2, "normal");
    links_asleep(&p);
    let (am, bm) = (log_len(&p.alice), log_len(&p.bob));
    let mut sb = Sub::open(&p.bob);
    let mut sa = Sub::open(&p.alice);
    // The windows' connections, open before the clock starts: each number below is the step and one request alone
    let ca = Ctl::open(&p.alice, PROTO);
    let cb = Ctl::open(&p.bob, PROTO);
    let cand = |ip: &str| json!([{"candidate": format!("candidate:3 1 udp 41885439 {ip} 49200 typ relay raddr 192.0.2.10 rport 50000"), "mid": "0", "index": 0}]);
    let t = Instant::now();
    let r = ca.ok(json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}));
    let call = r["call"].as_str().unwrap().to_string();
    sb.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "incoming"
    })
    .expect("bob's app rings");
    let ring = t.elapsed();
    assert!(
        bob_asleep(&p),
        "a ringing call keeps the callee's link asleep"
    );
    let t = Instant::now();
    cb.ok(json!({"cmd": "call_answer", "call": call, "sdp": SDP}));
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "answered"
    })
    .expect("alice's call is answered");
    let answer = t.elapsed();
    let t = Instant::now();
    ca.ok(json!({"cmd": "call_ice", "call": call, "candidates": cand("198.51.100.4")}));
    sb.wait("call_signal", T, |e| {
        e["call"] == call.as_str() && e["signal"]["ice"].is_object()
    })
    .expect("alice's candidate reaches bob");
    let ice = t.elapsed();
    cb.ok(
        json!({"cmd": "call_ice", "call": call, "candidates": cand("198.51.100.5"), "end": true}),
    );
    sa.wait("call_signal", T, |e| {
        e["call"] == call.as_str() && e["signal"]["ice"].is_object()
    })
    .expect("bob's candidate reaches alice");
    // An ICE restart after a network change
    ca.ok(json!({"cmd": "call_renegotiate", "call": call, "kind": "offer", "sdp": SDP}));
    sb.wait("call_signal", T, |e| {
        e["call"] == call.as_str() && e["signal"]["renegotiate"].is_object()
    })
    .expect("alice's new offer reaches bob");
    assert!(
        bob_asleep(&p),
        "a running call keeps the callee's link asleep"
    );
    let t = Instant::now();
    cb.ok(json!({"cmd": "call_hangup", "call": call, "reason": "ended"}));
    let end = sa
        .wait("call", T, |e| {
            e["call"] == call.as_str() && e["phase"] == "ended"
        })
        .expect("bob's hang-up reaches alice");
    let hangup = t.elapsed();
    assert_eq!(end["reason"], "ended", "{end}");
    assert!(bob_asleep(&p), "the callee's link slept through the call");
    for (n, mark) in [(&p.alice, am), (&p.bob, bm)] {
        let log = log_since(n, mark);
        assert!(
            !log.contains("dialing the contact"),
            "{} dialled for the call: {log}",
            n.name
        );
    }
    eprintln!(
        "MEASURE call through the mailboxes, trust 2, loopback: call_start to the contact's ring {} ms, answer to \
         answered {} ms, one candidate {} ms, hang-up to ended {} ms",
        ring.as_millis(),
        answer.as_millis(),
        ice.as_millis(),
        hangup.as_millis()
    );
    assert!(ring < Duration::from_secs(3), "the ring took {ring:?}");
    assert!(
        answer < Duration::from_secs(2),
        "the answer took {answer:?}"
    );
}
