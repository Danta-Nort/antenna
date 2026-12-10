// SPDX-License-Identifier: AGPL-3.0-only
//! "Typing" through the mailbox (PROTOCOL §35, MAILBOX §4.11, CONTROL §52, D-231): the owner's `typing` reaches a
//! contact this node shows its presence to as a quiet frame through the contact's mailbox server, at most one per 5 s;
//! the contact shows it until it is turned off, a message arrives or 15 s pass; nobody else gets anything, and a
//! receiver never shows a contact it keeps Blocked. Two or three real `antennad` and the M1 `antenna-server` in the
//! test process on loopback (plain HTTP only through the debug-only `--test-mailbox-http`, as in `mailbox.rs`).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test typing`.

#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    sync::mpsc,
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

/// The M1 server on its own thread and runtime, its store in memory.
struct MbxServer {
    url: String,
    stop: Option<mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
        let (tx, rx) = mpsc::channel();
        let (stop_tx, stop_rx) = mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let cfg = antenna_server::Config {
                    listen: "127.0.0.1:0".parse().unwrap(),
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
            stop: Some(stop_tx),
            thread: Some(thread),
        }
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

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn node(root: &std::path::Path, relay: &LocalRelay, name: &str, extra: &[&str]) -> Node {
    let mut n = Node::new(root, name, Net::LocalRelay(relay.url.clone()));
    n.extra_args = vec!["--test-mailbox-http".into()];
    n.extra_args.extend(extra.iter().map(|s| s.to_string()));
    n.start();
    n.init();
    n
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

/// The owner's `typing`: its outcome.
fn typing(n: &Node, contact: &str, on: bool) -> String {
    let r = ok(n, json!({"cmd": "typing", "contact": contact, "on": on}));
    assert_eq!(r["type"], "typing", "{r}");
    assert_eq!(r["on"], on, "{r}");
    r["outcome"].as_str().unwrap().to_string()
}

fn closeness(n: &Node, contact: &str, level: &str) {
    ok(
        n,
        json!({"cmd": "closeness_set", "contact": contact, "level": level}),
    );
}

/// An owner subscription (x-control/9).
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
        let mut sub = Sub {
            lines: BufReader::new(s),
        };
        assert!(
            sub.wait("subscribed", T, |_| true).is_some(),
            "the subscription opens"
        );
        sub
    }

    /// The next event of `kind` that passes `f`, within `within`.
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

    /// The next `typing` event from `contact`: whether it is on.
    fn typing(&mut self, contact: &str, within: Duration) -> Option<bool> {
        self.wait("typing", within, |e| e["contact"] == contact)
            .map(|e| e["on"].as_bool().unwrap())
    }
}

/// Both sides use the server, and `a` writes to `b`'s mailbox.
fn mailboxes(server: &MbxServer, nodes: &[&Node]) {
    for n in nodes {
        n.owner_json(&["mailbox", "on", "--server", &server.url]);
    }
}

fn writes_to(a: &Node, contact: &str) {
    wait_until(
        &format!("{} to write to {contact}'s mailbox", a.name),
        T,
        || {
            let st = a.json(&["mailbox"]);
            st["links"]
                .as_array()
                .unwrap()
                .iter()
                .any(|l| l["contact"] == contact && l["writes"] == "mailbox")
        },
    );
}

/// Alice types to Bob (level 3 both ways): Bob sees it through his mailbox server; one frame per 5 s; off by the
/// frame, by Alice's message and by itself after 15 s; Bob's history gains nothing but the message.
#[test]
fn typing_reaches_a_contact_through_the_mailbox_and_goes_off_three_ways() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let a = node(root.path(), &relay, "alice", &[]);
    let b = node(root.path(), &relay, "bob", &[]);
    mailboxes(&server, &[&a, &b]);
    pair(&a, &b, 3);
    writes_to(&a, "bob");
    let mut sb = Sub::open(&b);

    // On: it goes now, and Bob sees it
    assert_eq!(typing(&a, "bob", true), "sent");
    assert_eq!(sb.typing("alice", Duration::from_secs(15)), Some(true));
    // Inside the 5 s: the same again changes nothing; off waits for the window's end
    let t0 = Instant::now();
    assert_eq!(typing(&a, "bob", true), "unchanged");
    assert_eq!(typing(&a, "bob", false), "later");
    assert_eq!(sb.typing("alice", Duration::from_secs(15)), Some(false));
    assert!(
        t0.elapsed() >= Duration::from_millis(2500),
        "the off went at the end of the window, not at once: {:?}",
        t0.elapsed()
    );

    // A message turns it off
    std::thread::sleep(Duration::from_secs(5));
    assert_eq!(typing(&a, "bob", true), "sent");
    assert_eq!(sb.typing("alice", Duration::from_secs(15)), Some(true));
    a.json(&["send", "bob", "here it is", "--wait", "0"]);
    assert_eq!(
        sb.typing("alice", Duration::from_secs(20)),
        Some(false),
        "the message turned it off"
    );

    // Off by itself 15 s after the last frame
    std::thread::sleep(Duration::from_secs(5));
    assert_eq!(typing(&a, "bob", true), "sent");
    assert_eq!(sb.typing("alice", Duration::from_secs(15)), Some(true));
    let on_at = Instant::now();
    assert_eq!(sb.typing("alice", Duration::from_secs(25)), Some(false));
    let after = on_at.elapsed();
    assert!(
        after >= Duration::from_secs(13) && after <= Duration::from_secs(18),
        "off by itself after 15 s, not {after:?}"
    );

    // Nothing of it is in Bob's history: the message only
    let msgs: Vec<Value> = b.json(&["history", "alice", "--limit", "100"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in")
        .cloned()
        .collect();
    assert_eq!(msgs.len(), 1, "{msgs:?}");
    assert_eq!(msgs[0]["text"], "here it is");
}

/// Nothing goes to a contact this node shows no presence to (level 2, Normal) until the owner keeps it Close, and
/// nothing to a node that does not list `typing/1`.
#[test]
fn typing_goes_only_to_contacts_the_presence_rule_allows_and_that_take_it() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let a = node(root.path(), &relay, "alice", &[]);
    let b = node(
        root.path(),
        &relay,
        "bob",
        &["--test-hide-feature", "typing/1"],
    );
    let c = node(root.path(), &relay, "carol", &[]);
    mailboxes(&server, &[&a, &b, &c]);
    pair(&a, &b, 3);
    pair(&a, &c, 2);
    writes_to(&a, "bob");
    writes_to(&a, "carol");
    let mut sc = Sub::open(&c);

    // Bob's node does not take it, even at level 3
    assert_eq!(typing(&a, "bob", true), "update");
    // Carol at level 2, Normal: Alice shows her no presence (D-174), so nothing goes
    assert_eq!(typing(&a, "carol", true), "presence");
    assert_eq!(
        sc.typing("alice", Duration::from_secs(8)),
        None,
        "nothing reached Carol"
    );
    // Kept Close, she gets it
    closeness(&a, "carol", "close");
    assert_eq!(typing(&a, "carol", true), "sent");
    assert_eq!(sc.typing("alice", Duration::from_secs(15)), Some(true));
}

/// A sender that skips its own rules (a modified node) still never shows on a receiver that keeps it Blocked; the
/// same frames show once the receiver keeps it Normal again (the positive control).
#[test]
fn a_receiver_never_shows_the_typing_of_a_contact_it_keeps_blocked() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let a = node(
        root.path(),
        &relay,
        "alice",
        &["--test-pairing-tamper", "typing_anyway"],
    );
    let b = node(root.path(), &relay, "bob", &[]);
    mailboxes(&server, &[&a, &b]);
    pair(&a, &b, 2);
    writes_to(&a, "bob");
    closeness(&b, "alice", "blocked");
    let mut sb = Sub::open(&b);
    assert_eq!(typing(&a, "bob", true), "sent", "the modified sender sends");
    assert_eq!(
        sb.typing("alice", Duration::from_secs(8)),
        None,
        "a blocked contact's typing is never shown"
    );
    closeness(&b, "alice", "normal");
    let mut shown = None;
    for _ in 0..5 {
        assert_eq!(typing(&a, "bob", true), "sent");
        shown = sb.typing("alice", Duration::from_secs(4));
        if shown.is_some() {
            break;
        }
    }
    assert_eq!(shown, Some(true), "the same frames show once unblocked");
}
