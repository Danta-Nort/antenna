// SPDX-License-Identifier: AGPL-3.0-only
//! Closeness and the wake signal between two real daemons (PROTOCOL §30, CONTROL §42, D-174; experimental): the
//! receiving node enforces its own level whatever the sender does. A blocked contact's messages and calls reach
//! nothing; a limited contact's are silent and its calls never ring; a wake rings only from a contact kept at
//! `family`, within the limits, also against a sender that ignores them (`--test-pairing-tamper ring_anyway`, debug
//! builds only).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test closeness`.
#![cfg(unix)]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

const T: Duration = Duration::from_secs(20);
/// How long a test waits to be sure something did not happen.
const QUIET: Duration = Duration::from_secs(3);
const SDP: &str = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n\
m=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\n\
a=fingerprint:sha-256 AB:CD:EF:01\r\n\
a=candidate:1 1 udp 2122260223 192.0.2.10 50000 typ host\r\n";

fn nodes(root: &std::path::Path, specs: &[(&str, &[&str])]) -> Vec<Node> {
    nodes_on(root, &Net::Local, specs)
}

fn nodes_on(root: &std::path::Path, net: &Net, specs: &[(&str, &[&str])]) -> Vec<Node> {
    specs
        .iter()
        .map(|(n, extra)| {
            let mut x = Node::new(root, n, net.clone());
            x.extra_args = extra.iter().map(|s| s.to_string()).collect();
            x.start();
            x.init();
            x
        })
        .collect()
}

/// One owner request (x-control/9) on a fresh connection with a held session: the final line.
fn owner(n: &Node, req: Value) -> Value {
    let held = n.held_session();
    let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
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

fn set(n: &Node, contact: &str, level: &str) -> Value {
    let c = ok(
        n,
        json!({"cmd": "closeness_set", "contact": contact, "level": level}),
    );
    assert_eq!(c["contacts"][0]["closeness"], level, "{c}");
    c
}

fn history(n: &Node, contact: &str) -> Vec<Value> {
    ok(n, json!({"cmd": "history", "contact": contact}))["messages"]
        .as_array()
        .unwrap()
        .clone()
}

fn wakes(n: &Node, contact: &str) -> Vec<Value> {
    history(n, contact)
        .into_iter()
        .filter(|m| m["kind"] == "wake")
        .collect()
}

fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < T, "timeout waiting for {what}");
        std::thread::sleep(Duration::from_millis(150));
    }
}

/// An owner subscription (x-control/9), read with a timeout.
struct Sub {
    lines: BufReader<UnixStream>,
}

impl Sub {
    fn open(n: &Node) -> Self {
        let held = n.held_session();
        let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(300)))
            .unwrap();
        let hello =
            json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
        writeln!(s, "{hello}").unwrap();
        writeln!(s, "{}", json!({"req": {"cmd": "subscribe"}})).unwrap();
        std::mem::forget(held);
        Sub {
            lines: BufReader::new(s),
        }
    }

    /// The first event of `kind` that `f` accepts within `within`.
    fn wait(&mut self, kind: &str, within: Duration, f: impl Fn(&Value) -> bool) -> Option<Value> {
        let t = Instant::now();
        while t.elapsed() < within {
            let mut l = String::new();
            if let Ok(n) = self.lines.read_line(&mut l)
                && n > 0
                && let Ok(v) = serde_json::from_str::<Value>(&l)
                && v["event"]["kind"] == kind
                && f(&v["event"])
            {
                return Some(v["event"].clone());
            }
        }
        None
    }
}

/// Bob makes Alice family; Alice's node learns it may wake Bob (and Bob's own level of Alice does not move).
fn family(a: &Node, b: &Node) {
    set(b, "alice", "family");
    wait_until("alice may wake bob", || {
        ok(a, json!({"cmd": "ring_state", "contact": "bob"}))["may_ring"] == true
    });
    assert_eq!(a.contact("bob")["closeness"], "normal");
    assert_eq!(a.contact("bob")["may_ring"], true);
    assert_eq!(b.contact("alice")["may_ring"], Value::Null);
}

fn ring(a: &Node, kind: &str) -> Value {
    owner(
        a,
        json!({"cmd": "ring_send", "contact": "bob", "kind": kind}),
    )
}

/// The newest wake row on Bob's side once it has arrived (one more than `before`).
fn arrived(b: &Node, before: usize) -> Value {
    let mut last = Value::Null;
    wait_until("the wake reaches bob", || {
        let w = wakes(b, "alice");
        let got = w.len() > before;
        if got {
            last = w.last().unwrap().clone();
        }
        got
    });
    last
}

/// A wake of family rings on the receiver, and "I'm OK" goes back to the sender's history. Lowering the level takes
/// effect at once: the next wake does not ring, and the sender's node soon refuses to send one.
#[test]
fn a_wake_from_family_rings_and_is_answered() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    // Not family yet: the sender's own node refuses
    let r = ring(a, "wake");
    assert_eq!(r["err"]["code"], "forbidden", "{r}");
    family(a, b);

    let mut sb = Sub::open(b);
    let r = ring(a, "wake");
    assert!(r.get("ok").is_some(), "{r}");
    let ev = sb
        .wait("ring", T, |e| e["ring"]["contact"] == "alice")
        .expect("Bob's phone rings");
    assert_eq!(ev["ring"]["kind"], "wake");
    let id = ev["ring"]["id"].as_str().unwrap().to_string();
    let w = arrived(b, 0);
    assert_eq!(w["wake"]["rang"], true, "{w}");
    assert_eq!(w["text"], "");
    let st = ok(b, json!({"cmd": "ring_state", "contact": "alice"}));
    assert_eq!(st["ringing"][0]["id"], id.as_str(), "{st}");

    let st = ok(
        b,
        json!({"cmd": "ring_answer", "contact": "alice", "id": id, "answer": "ok"}),
    );
    assert!(st["ringing"].as_array().unwrap().is_empty(), "{st}");
    wait_until("Alice sees I'm OK", || {
        wakes(a, "bob")
            .iter()
            .any(|m| m["wake"]["kind"] == "ok" && m["wake"]["ref"] == id.as_str())
    });
    // Wakes and the `closeness` message are history like any other: both copies stay whole (their display text is
    // part of the local check, TROUBLESHOOTING 2026-12-01)
    for (n, c) in [(a, "bob"), (b, "alice")] {
        let h = &n.contact(c)["history"];
        assert_ne!(h["state"], "mismatch", "{h}");
        assert_eq!(h["send_blocked"], false, "{h}");
    }
    // A wake that did not ring here cannot be answered
    let r = owner(
        b,
        json!({"cmd": "ring_answer", "contact": "alice", "id": "00".repeat(32), "answer": "ok"}),
    );
    assert_eq!(r["err"]["code"], "not_found", "{r}");

    // Lower to close: at once, the next wake is an ordinary item
    set(b, "alice", "close");
    let n = wakes(b, "alice").len();
    let r = ring(a, "sos");
    // Alice's node may not have heard "no" yet; either way nothing rings at Bob
    assert!(
        r.get("ok").is_some() || r["err"]["code"] == "forbidden",
        "{r}"
    );
    if r.get("ok").is_some() {
        let w = arrived(b, n);
        assert_eq!(w["wake"]["rang"], false, "{w}");
        assert!(sb.wait("ring", QUIET, |_| true).is_none());
    }
    wait_until("alice may no longer wake bob", || {
        ok(a, json!({"cmd": "ring_state", "contact": "bob"}))["may_ring"] == false
    });
}

/// The receiver's limits hold against a sender that ignores the contact's word and its own count: 3 wakes an hour,
/// one SOS per 2 minutes; a wake from a contact not kept at `family` (a forged claim) rings nothing. Negative controls
/// (each seen failing once): with the hourly count of `closeness::decide` removed, the fourth wake rang; with the
/// `family` check removed, the wake to a `normal` receiver rang.
#[test]
fn the_receiver_holds_the_limits_against_a_sender_that_ignores_them() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &[
            ("alice", &["--test-pairing-tamper", "ring_anyway"]),
            ("bob", &[]),
        ],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    let mut sb = Sub::open(b);

    // Bob keeps Alice `normal`: her node sends anyway (as a forged "you may" would make it), nothing rings
    assert_eq!(b.contact("alice")["closeness"], "normal");
    let r = ring(a, "sos");
    assert!(r.get("ok").is_some(), "{r}");
    let w = arrived(b, 0);
    assert_eq!(w["wake"]["rang"], false, "{w}");
    assert!(
        sb.wait("ring", QUIET, |_| true).is_none(),
        "normal: no ring"
    );
    // Alice says she lets Bob wake her: it changes nothing of Bob's levels
    set(a, "bob", "family");
    wait_until("bob may wake alice", || {
        ok(b, json!({"cmd": "ring_state", "contact": "alice"}))["may_ring"] == true
    });
    assert_eq!(b.contact("alice")["closeness"], "normal");
    let n = wakes(b, "alice").len();
    assert!(ring(a, "wake").get("ok").is_some());
    assert_eq!(arrived(b, n)["wake"]["rang"], false);

    // Family: three wakes ring, the fourth does not
    set(b, "alice", "family");
    let mut ids = Vec::new();
    for i in 0..4 {
        let n = wakes(b, "alice").len();
        assert!(ring(a, "wake").get("ok").is_some());
        let w = arrived(b, n);
        assert_eq!(w["wake"]["rang"], i < 3, "wake {i}: {w}");
        ids.push(w["id"].as_str().unwrap().to_string());
    }
    // SOS: not counted with the wakes, one per 2 minutes
    let n = wakes(b, "alice").len();
    assert!(ring(a, "sos").get("ok").is_some());
    assert_eq!(arrived(b, n)["wake"]["rang"], true);
    let n = wakes(b, "alice").len();
    assert!(ring(a, "sos").get("ok").is_some());
    assert_eq!(arrived(b, n)["wake"]["rang"], false);

    // Exactly the four that were allowed rang
    let mut rang = 0;
    while sb
        .wait("ring", Duration::from_millis(500), |_| true)
        .is_some()
    {
        rang += 1;
    }
    assert_eq!(rang, 4, "3 wakes and 1 SOS");
}

/// After the owner dismisses a wake, the contact's next wake does not ring for 10 minutes; an SOS still does. Negative
/// control (seen failing once): with the dismissal cooldown of `closeness::decide` removed, the second wake rang.
#[test]
fn a_dismissal_quiets_the_next_wake() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    family(a, b);
    assert!(ring(a, "wake").get("ok").is_some());
    let w = arrived(b, 0);
    assert_eq!(w["wake"]["rang"], true, "{w}");
    let st = ok(
        b,
        json!({"cmd": "ring_answer", "contact": "alice", "id": w["id"], "answer": "dismiss"}),
    );
    assert!(st["ringing"].as_array().unwrap().is_empty(), "{st}");
    assert!(ring(a, "wake").get("ok").is_some());
    let w = arrived(b, 1);
    assert_eq!(
        w["wake"]["rang"], false,
        "within 10 minutes of a dismissal: {w}"
    );
    assert!(ring(a, "sos").get("ok").is_some());
    let w = arrived(b, 2);
    assert_eq!(w["wake"]["rang"], true, "an SOS is not quieted: {w}");
    let answered = wakes(b, "alice");
    assert_eq!(answered[0]["wake"]["answer"], "dismiss", "{answered:?}");
}

/// An honest sender counts its own wakes and says when the next may go.
#[test]
fn the_senders_node_counts_its_own_wakes() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    family(a, b);
    for _ in 0..3 {
        let r = ring(a, "wake");
        assert!(r.get("ok").is_some(), "{r}");
    }
    let r = ring(a, "wake");
    assert_eq!(r["err"]["code"], "rate_limited", "{r}");
    let st = ok(a, json!({"cmd": "ring_state", "contact": "bob"}));
    assert!(st["next_wake_ms"].as_u64().unwrap() > 0, "{st}");
    assert_eq!(st["next_sos_ms"], 0);
    assert!(ring(a, "sos").get("ok").is_some());
    let r = ring(a, "sos");
    assert_eq!(r["err"]["code"], "rate_limited", "{r}");
    // Unknown kinds and levels are refused
    assert_eq!(ring(a, "ok")["err"]["code"], "bad_request");
    let r = owner(
        a,
        json!({"cmd": "closeness_set", "contact": "bob", "level": "friend"}),
    );
    assert_eq!(r["err"]["code"], "bad_request", "{r}");
}

/// Blocked: messages and calls are taken and reach nothing (the sender sees them delivered, its call unanswered), and
/// what was written while blocked stays hidden after an unblock. Limited: messages arrive marked silent, calls are
/// missed without a ring. Negative control (seen failing once): with the blocked branch of `after_receive` removed,
/// Bob's subscription got the message.
#[test]
fn blocked_reaches_nothing_and_limited_is_silent() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    a.send("bob", "before");
    wait_until("the first message", || history(b, "alice").len() == 1);
    let mut sb = Sub::open(b);

    set(b, "alice", "blocked");
    let s = a.send("bob", "while blocked");
    let id = s["id"].as_str().unwrap().to_string();
    wait_until("Alice sees it delivered", || {
        history(a, "bob")
            .iter()
            .any(|m| m["id"] == id.as_str() && m["status"] == "delivered")
    });
    assert!(
        sb.wait("message", QUIET, |e| e["contact"] == "alice")
            .is_none(),
        "a blocked contact's message reaches no subscriber"
    );
    assert_eq!(history(b, "alice").len(), 1);
    assert_eq!(b.contact("alice")["unread"], 1, "only the one before");
    let r = owner(
        a,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    assert!(
        sb.wait("call", QUIET, |_| true).is_none(),
        "a blocked contact's call never reaches the app"
    );
    let call = r["ok"]["call"].as_str().unwrap().to_string();
    let _ = owner(
        a,
        json!({"cmd": "call_hangup", "call": call, "reason": "canceled"}),
    );

    set(b, "alice", "limited");
    a.send("bob", "while limited");
    let m = sb
        .wait("message", T, |e| e["contact"] == "alice")
        .expect("a limited contact's message arrives");
    assert_eq!(m["message"]["silent"], true, "{m}");
    assert_eq!(m["message"]["text"], "while limited");
    let r = owner(
        a,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    let call = r["ok"]["call"].as_str().unwrap().to_string();
    let c = sb
        .wait("call", T, |e| e["call"] == call.as_str())
        .expect("the call is logged");
    assert_eq!(c["phase"], "ended", "a missed call, never a ring: {c}");
    assert_eq!(c["reason"], "no_answer", "{c}");
    let _ = owner(
        a,
        json!({"cmd": "call_hangup", "call": call, "reason": "canceled"}),
    );

    set(b, "alice", "normal");
    let texts: Vec<String> = history(b, "alice")
        .iter()
        .map(|m| m["text"].as_str().unwrap_or("").to_string())
        .collect();
    assert_eq!(
        texts,
        ["before", "while limited"],
        "the blocked one stays hidden"
    );
}

/// The link's connection as each side sees it, and the presence it shows.
fn seen(n: &Node, contact: &str) -> (bool, String) {
    let c = n.contact(contact);
    (
        c["transport"]["connected"] == true,
        c["presence"].as_str().unwrap_or("?").to_string(),
    )
}

/// Long enough for an idle connection to be closed twice over (`--presence-idle-ms 1500`).
const IDLE: Duration = Duration::from_secs(4);
const QUICK_IDLE: &[&str] = &["--presence-idle-ms", "1500"];

/// Presence follows trust or closeness (PROTOCOL §30.1): at level 2 the connection is closed when idle, unless the
/// contact is close (or family), and then a call says "ringing" too. Negative control (seen failing once): with the
/// `close` / `family` arm of `closeness::shares_presence` giving the trust rule, the close contacts' connection was
/// closed when idle.
#[test]
fn close_contacts_see_presence_at_level_two() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let net = Net::LocalRelay(relay.url.clone());
    let ns = nodes_on(
        root.path(),
        &net,
        &[("alice", QUICK_IDLE), ("bob", QUICK_IDLE)],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    a.send("bob", "hi");
    std::thread::sleep(IDLE);
    assert_eq!(
        seen(a, "bob"),
        (false, "not_tracked".into()),
        "level 2: closed when idle"
    );

    set(a, "bob", "close");
    set(b, "alice", "close");
    a.send("bob", "close now");
    wait_until("the connection is up", || seen(a, "bob").0);
    std::thread::sleep(IDLE);
    assert_eq!(seen(a, "bob"), (true, "online".into()), "close: kept");
    assert_eq!(seen(b, "alice"), (true, "online".into()), "close: kept");

    let mut sa = Sub::open(a);
    let r = owner(
        a,
        json!({"cmd": "call_start", "contact": "bob", "media": "audio", "sdp": SDP}),
    );
    assert!(r.get("ok").is_some(), "{r}");
    let call = r["ok"]["call"].as_str().unwrap().to_string();
    sa.wait("call", T, |e| {
        e["call"] == call.as_str() && e["phase"] == "ringing"
    })
    .expect("a close contact's phone says it rings");
    let _ = owner(
        a,
        json!({"cmd": "call_hangup", "call": call, "reason": "canceled"}),
    );
}

/// A limited contact gets no presence whatever the trust level (PROTOCOL §30.1): at level 4 the connection is kept
/// until the owner makes the contact limited, then closed when idle, and the owner's side stops tracking. Negative
/// control (seen failing once): with the `blocked` / `limited` arm of `closeness::shares_presence` removed, the
/// connection stayed up.
#[test]
fn a_limited_contact_gets_no_presence_at_level_four() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &[("alice", QUICK_IDLE), ("bob", QUICK_IDLE)]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    a.send("bob", "hi");
    std::thread::sleep(IDLE);
    assert_eq!(seen(a, "bob"), (true, "online".into()), "level 4 keeps it");

    set(a, "bob", "limited");
    std::thread::sleep(IDLE);
    assert_eq!(
        seen(a, "bob"),
        (false, "not_tracked".into()),
        "{:?}",
        seen(a, "bob")
    );
    assert_eq!(
        seen(b, "alice"),
        (false, "offline".into()),
        "bob no longer sees alice online"
    );
}

/// The drawn picture `n` shows for `contact`, if any (`antenna picture --json`).
fn picture_of(n: &Node, contact: &str) -> Option<String> {
    n.json(&["picture"])["pictures"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["contact"] == contact && p["agent"].is_null())
        .and_then(|p| p["drawn"].as_str().map(str::to_string))
}

/// A blocked contact gets none of the owner's picture changes, not even a removal (it would tell), and keeps showing
/// the picture it had; unblocking brings it up to date at once (PROTOCOL §30.1, CIRCLES §3).
#[test]
fn a_blocked_contact_gets_no_new_picture_until_unblocked() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    b.json(&["picture", "set", "set1/fox"]);
    wait_until("alice sees bob's fox", || {
        picture_of(a, "bob").as_deref() == Some("set1/fox")
    });

    set(b, "alice", "blocked");
    // Bob still writes to Alice (blocking decides what Bob receives): a text written after each change arrives after
    // any picture message the change would have queued, since a side's history is delivered in order
    let after = |text: &str| {
        b.send("alice", text);
        wait_until(text, || history(a, "bob").iter().any(|m| m["text"] == text));
    };
    b.json(&["picture", "set", "set2/wolf"]);
    after("after the wolf");
    assert_eq!(
        picture_of(a, "bob").as_deref(),
        Some("set1/fox"),
        "a blocked contact keeps the old picture"
    );
    b.json(&["picture", "remove"]);
    after("after the removal");
    assert_eq!(
        picture_of(a, "bob").as_deref(),
        Some("set1/fox"),
        "no removal either"
    );

    b.json(&["picture", "set", "set2/wolf"]);
    set(b, "alice", "normal");
    wait_until("unblocked, alice sees the wolf", || {
        picture_of(a, "bob").as_deref() == Some("set2/wolf")
    });
}

/// Bob's files from Alice (`antenna files pending --all`).
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn files_of(n: &Node) -> Vec<Value> {
    n.json(&["files", "pending", "--all"])["files"]
        .as_array()
        .unwrap()
        .clone()
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn file_of(n: &Node, id: &str) -> Value {
    files_of(n)
        .into_iter()
        .find(|f| f["id"] == id)
        .unwrap_or(Value::Null)
}

/// The bytes under a directory (the blobs of a quarantine).
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn bytes_under(p: &std::path::Path) -> u64 {
    let mut n = 0;
    if let Ok(rd) = std::fs::read_dir(p) {
        for e in rd.flatten() {
            let Ok(m) = e.metadata() else { continue };
            n += if m.is_dir() {
                bytes_under(&e.path())
            } else {
                m.len()
            };
        }
    }
    n
}

/// Alice shares a file of `size` bytes that does not compress; its file ID once Bob's node has the offer delivered.
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn share_delivered(a: &Node, root: &std::path::Path, name: &str, size: usize) -> String {
    let mut x = 0x9e37_79b9_7f4a_7c15_u64 ^ name.len() as u64;
    let data: Vec<u8> = (0..size)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect();
    let src = root.join("src").join(name);
    std::fs::create_dir_all(src.parent().unwrap()).unwrap();
    std::fs::write(&src, data).unwrap();
    let v = a.json(&["share", "bob", src.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    let msg = v["message_id"].as_str().unwrap().to_string();
    wait_until("Alice sees the offer delivered", || {
        history(a, "bob")
            .iter()
            .any(|m| m["id"] == msg.as_str() && m["status"] == "delivered")
    });
    v["id"].as_str().unwrap().to_string()
}

/// Limited: a file from the contact is recorded and waits for the owner's tap; nothing is downloaded, also across a
/// restart, while the sender sees its offer delivered as usual. `file_fetch` runs the normal download and check;
/// raising the level releases no file that already waits, and the next file downloads by itself. An agent has no
/// such command. Negative control (seen failing once): with `tap::waits_at` answering false, Bob's file was no
/// longer `fetch_on_tap`.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn a_limited_contacts_file_waits_for_the_owners_tap() {
    const SIZE: usize = 512 * 1024;
    let root = tempfile::tempdir().unwrap();
    let mut ns = nodes(root.path(), &[("alice", &[]), ("bob", &[])]);
    pair(&ns[0], &ns[1], 3);
    let tok = ns[1].agent_add("claude", &["--local-level", "0"]);
    set(&ns[1], "alice", "limited");
    let quarantine = ns[1].dir.join("quarantine");

    let lake = share_delivered(&ns[0], root.path(), "lake.bin", SIZE);
    let hill = share_delivered(&ns[0], root.path(), "hill.bin", SIZE);
    for id in [&lake, &hill] {
        wait_until("Bob has the offer", || !file_of(&ns[1], id).is_null());
    }
    std::thread::sleep(QUIET);
    for id in [&lake, &hill] {
        let f = file_of(&ns[1], id);
        assert_eq!(f["fetch_on_tap"], true, "the file waits: {f}");
        assert_eq!(f["state"], "offered", "nothing downloaded: {f}");
        assert_eq!(f["size"], SIZE, "{f}");
        assert!(f["name"].as_str().unwrap().ends_with(".bin"), "{f}");
    }
    assert!(
        bytes_under(&quarantine) < SIZE as u64,
        "no file bytes in quarantine: {}",
        bytes_under(&quarantine)
    );

    // A restart resumes no download of a waiting file
    ns[1].stop();
    ns[1].start();
    ns[1].unlock();
    std::thread::sleep(QUIET);
    let (a, b) = (&ns[0], &ns[1]);
    for id in [&lake, &hill] {
        let f = file_of(b, id);
        assert_eq!(
            (f["state"].as_str(), f["fetch_on_tap"].as_bool()),
            (Some("offered"), Some(true)),
            "still waiting after a restart: {f}"
        );
    }
    assert!(bytes_under(&quarantine) < SIZE as u64);

    // An agent cannot fetch: no such command
    let (c, v) = b.agent(&tok, &["files", "fetch", &lake]);
    assert_eq!(
        (c, v["error"].as_str()),
        (2, Some("unknown_command")),
        "{v}"
    );
    assert_eq!(file_of(b, &lake)["fetch_on_tap"], true);

    // The owner's tap: the normal download and check
    let f = b.json(&["files", "fetch", &lake[..12]]);
    assert_eq!(f["state"], "offered", "{f}");
    assert!(f.get("fetch_on_tap").is_none(), "{f}");
    wait_until("the fetched file is checked", || {
        file_of(b, &lake)["state"] == "checked"
    });
    // Random bytes are an unknown type: the check ran in its sandbox and says so
    let checked = file_of(b, &lake);
    assert!(
        checked["verdict"].is_string() && checked["sandbox"].is_string(),
        "{checked}"
    );
    assert!(bytes_under(&quarantine) >= SIZE as u64);
    let out = b.x(&["--json", "files", "fetch", &lake]);
    let e = last_json(&out.stdout);
    assert_eq!(e["error"], "bad_state", "a second tap: {e}");

    // Raising the level releases nothing that waits; the next file downloads by itself
    set(b, "alice", "normal");
    let pond = share_delivered(a, root.path(), "pond.bin", SIZE);
    wait_until("a file at normal is checked by itself", || {
        file_of(b, &pond)["state"] == "checked"
    });
    assert!(file_of(b, &pond).get("fetch_on_tap").is_none());
    let f = file_of(b, &hill);
    assert_eq!(
        (f["state"].as_str(), f["fetch_on_tap"].as_bool()),
        (Some("offered"), Some(true)),
        "an older file still waits: {f}"
    );
    b.json(&["files", "fetch", &hill]);
    wait_until("the older file is checked after the tap", || {
        file_of(b, &hill)["state"] == "checked"
    });
}
