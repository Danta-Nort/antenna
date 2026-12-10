// SPDX-License-Identifier: AGPL-3.0-only
//! The side's own name and read receipts between two real daemons (PROTOCOL §31, CONTROL §44, D-185): names cross on
//! pairing and follow changes, an existing link learns the name with no new pairing, the owner's reads reach the
//! sender as `read_ms` and a `message_status` event, never as a line of either chat, and nothing goes to a contact
//! kept at `limited`.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test names`.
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
const QUIET: Duration = Duration::from_secs(4);

/// Nodes on a local relay: a new person comes in at trust level 2, which works only through a relay (SPEC §4).
fn nodes(root: &std::path::Path, relay: &LocalRelay, names: &[&str]) -> Vec<Node> {
    names
        .iter()
        .map(|n| {
            let mut x = Node::new(root, n, Net::LocalRelay(relay.url.clone()));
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

fn set_name(n: &Node, name: &str) {
    let r = ok(n, json!({"cmd": "profile_name_set", "name": name}));
    assert_eq!(r["type"], "profile_name", "{r}");
    assert_eq!(r["name"], name);
}

fn history(n: &Node, contact: &str) -> Vec<Value> {
    ok(n, json!({"cmd": "history", "contact": contact}))["messages"]
        .as_array()
        .unwrap()
        .clone()
}

fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < T, "timeout waiting for {what}");
        std::thread::sleep(Duration::from_millis(150));
    }
}

fn peer_name(n: &Node, contact: &str) -> Value {
    n.contact(contact)["peer_name"].clone()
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

/// Names set before pairing cross on the features exchange that follows it; a change and a removal follow at once,
/// with a `contact` event; an @name rule violation and control characters are refused here.
#[test]
fn names_cross_on_pairing_and_follow_changes() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &relay, &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    set_name(a, "Alice Martin");
    set_name(b, "Bob Stone");
    let r = owner(a, json!({"cmd": "profile_name_set", "name": "Al\u{7}ice"}));
    assert_eq!(r["err"]["code"], "bad_request", "{r}");
    pair(a, b, 2);
    wait_until("bob learns alice's name", || {
        peer_name(b, "alice") == "Alice Martin"
    });
    wait_until("alice learns bob's name", || {
        peer_name(a, "bob") == "Bob Stone"
    });
    assert_eq!(
        b.contact("alice")["label"],
        "alice",
        "the owner's label stays"
    );

    let mut sb = Sub::open(b);
    set_name(a, "Alice M.");
    let ev = sb
        .wait("contact", T, |e| e["contact"]["peer_name"] == "Alice M.")
        .expect("a contact event with the new name");
    assert_eq!(ev["contact"]["link_id"], b.contact("alice")["link_id"]);
    assert_eq!(peer_name(b, "alice"), "Alice M.");

    set_name(a, "");
    wait_until("the name is gone", || peer_name(b, "alice").is_null());
    // Service messages: never lines of either chat
    for (n, c) in [(a, "bob"), (b, "alice")] {
        assert!(
            history(n, c).iter().all(|m| m["kind"] == "text"),
            "{:?}",
            history(n, c)
        );
    }
}

/// A link made before the name was set learns it with no new pairing, also when the contact was off at the time.
#[test]
fn an_existing_link_learns_the_name() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let mut ns = nodes(root.path(), &relay, &["alice", "bob"]);
    pair(&ns[0], &ns[1], 3);
    assert!(peer_name(&ns[1], "alice").is_null());
    ns[1].stop();
    set_name(&ns[0], "Alice Martin");
    ns[1].start();
    ns[1].unlock();
    wait_until("bob learns alice's name after his restart", || {
        peer_name(&ns[1], "alice") == "Alice Martin"
    });
}

/// The person's window marks the chat read: `seen` when the opened chat shows the messages (the one call that sends
/// a read receipt), not for a peek, a list or a notification.
fn mark_read(n: &Node, contact: &str, seen: bool) {
    let seq = history(n, contact)
        .iter()
        .filter(|m| m["direction"] == "in")
        .map(|m| m["seq"].as_i64().unwrap())
        .max()
        .unwrap();
    ok(
        n,
        json!({"cmd": "mark_read", "contact": contact, "up_to_seq": seq, "seen": seen}),
    );
}

fn read_ms(n: &Node, contact: &str, text: &str) -> Value {
    history(n, contact)
        .into_iter()
        .find(|m| m["text"] == text)
        .unwrap_or_else(|| panic!("no {text:?}"))["read_ms"]
        .clone()
}

/// Bob reads Alice's message: Alice's history shows it read and her subscription hears `read`; neither chat shows the
/// receipt. At trust level 2 and `normal` (the defaults for a new person) reads go; at `limited` they never do.
#[test]
fn reads_reach_the_sender_and_never_from_limited() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &relay, &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    let mut sa = Sub::open(a);
    let sent = a.send("bob", "hello Bob");
    let id = sent["id"].as_str().unwrap().to_string();
    wait_until("the message reaches bob", || {
        history(b, "alice").iter().any(|m| m["text"] == "hello Bob")
    });
    assert!(read_ms(a, "bob", "hello Bob").is_null(), "not read yet");
    // Rendering the history and marking it read without the opened chat (a peek, the list, the CLI's inbox) sends
    // nothing
    assert!(!history(b, "alice").is_empty());
    mark_read(b, "alice", false);
    assert!(b.inbox().is_empty());
    assert!(
        sa.wait("message_status", QUIET, |e| e["status"] == "read")
            .is_none(),
        "a peek told alice"
    );
    assert!(read_ms(a, "bob", "hello Bob").is_null());
    // The opened chat shows it
    mark_read(b, "alice", true);
    let ev = sa
        .wait("message_status", T, |e| {
            e["status"] == "read" && e["id"] == id.as_str()
        })
        .expect("alice hears that bob read it");
    assert_eq!(ev["contact"], "bob");
    wait_until("alice's history shows it read", || {
        read_ms(a, "bob", "hello Bob").is_u64()
    });
    for (n, c) in [(a, "bob"), (b, "alice")] {
        let h = history(n, c);
        assert!(
            h.iter().all(|m| m["kind"] != "receipt"),
            "no receipt line: {h:?}"
        );
    }
    // Reading again tells nothing new
    mark_read(b, "alice", true);

    let r = ok(
        b,
        json!({"cmd": "closeness_set", "contact": "alice", "level": "limited"}),
    );
    assert_eq!(r["contacts"][0]["closeness"], "limited");
    a.send("bob", "second");
    wait_until("the second reaches bob", || {
        history(b, "alice").iter().any(|m| m["text"] == "second")
    });
    mark_read(b, "alice", true);
    std::thread::sleep(QUIET);
    assert!(
        read_ms(a, "bob", "second").is_null(),
        "a limited contact never hears a read"
    );
    // Back at normal, a message read then is told; the one read while limited stays untold
    ok(
        b,
        json!({"cmd": "closeness_set", "contact": "alice", "level": "normal"}),
    );
    a.send("bob", "third");
    wait_until("the third reaches bob", || {
        history(b, "alice").iter().any(|m| m["text"] == "third")
    });
    mark_read(b, "alice", true);
    wait_until("alice sees the third read", || {
        read_ms(a, "bob", "third").is_u64()
    });
    assert!(read_ms(a, "bob", "second").is_null());
}

/// The owner's "Read receipts" switch (D-200), both ways: Bob switched off tells nothing (also not after switching
/// on again for what he read meanwhile); Alice switched off sees no read time, also one taken before, and hears no
/// `read` status. Reads a third party would see are untouched. Owner only: the switch is absent for agents.
#[test]
fn the_read_receipts_switch_works_both_ways() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &relay, &["alice", "bob"]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    assert_eq!(
        ok(b, json!({"cmd": "read_receipts"}))["enabled"],
        true,
        "on by default"
    );
    let off = ok(b, json!({"cmd": "read_receipts_set", "enabled": false}));
    assert_eq!(off["enabled"], false, "{off}");
    let mut sa = Sub::open(a);
    let while_off = a.send("bob", "while off")["id"]
        .as_str()
        .unwrap()
        .to_string();
    wait_until("it reaches bob", || {
        history(b, "alice").iter().any(|m| m["text"] == "while off")
    });
    mark_read(b, "alice", true);
    assert!(
        sa.wait("message_status", QUIET, |e| e["status"] == "read"
            && e["id"] == while_off.as_str())
            .is_none(),
        "bob is off: nothing told"
    );
    assert!(read_ms(a, "bob", "while off").is_null());
    // Bob on again: what he read while off stays untold; a new read is told
    ok(b, json!({"cmd": "read_receipts_set", "enabled": true}));
    a.send("bob", "after");
    wait_until("it reaches bob", || {
        history(b, "alice").iter().any(|m| m["text"] == "after")
    });
    mark_read(b, "alice", true);
    wait_until("alice sees 'after' read", || {
        read_ms(a, "bob", "after").is_u64()
    });
    assert!(read_ms(a, "bob", "while off").is_null());

    // Alice switches off: the read time she had is hidden, and a new read is neither shown nor announced
    ok(a, json!({"cmd": "read_receipts_set", "enabled": false}));
    assert!(read_ms(a, "bob", "after").is_null(), "hidden while off");
    let third = a.send("bob", "third")["id"].as_str().unwrap().to_string();
    wait_until("it reaches bob", || {
        history(b, "alice").iter().any(|m| m["text"] == "third")
    });
    mark_read(b, "alice", true);
    assert!(
        sa.wait("message_status", QUIET, |e| e["status"] == "read"
            && e["id"] == third.as_str())
            .is_none(),
        "alice is off: no read status"
    );
    assert!(read_ms(a, "bob", "third").is_null());
    // Alice on again: the read taken before shows; the one that came while off was not taken
    ok(a, json!({"cmd": "read_receipts_set", "enabled": true}));
    assert!(read_ms(a, "bob", "after").is_u64());
    assert!(read_ms(a, "bob", "third").is_null());
}
