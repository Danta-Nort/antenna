// SPDX-License-Identifier: AGPL-3.0-only
//! Live streams through the mailbox (`live/1`, PROTOCOL §36, CONTROL §53, D-232): a program's reply grows at the
//! contact as it is written, one quiet frame per 250 ms, and its final message takes its place; a secret split across
//! two pieces is never shown and the bubble is erased; nothing of a stream is on the server's disk; lost frames are
//! asked for again and come as a snapshot; a node without `live/1` gets "typing…" and no frames. Two real `antennad`
//! and the M1 `antenna-server` in the test process on loopback (`--test-mailbox-http`, as in `typing.rs`).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test live`.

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

/// The M1 server on its own thread and runtime, its store in a folder the test reads.
struct MbxServer {
    url: String,
    dir: tempfile::TempDir,
    stop: Option<mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl MbxServer {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let data = dir.path().to_path_buf();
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

/// An owner subscription (x-control/9) that keeps every event it read.
struct Sub {
    lines: BufReader<UnixStream>,
    seen: Vec<Value>,
}

impl Sub {
    fn open(n: &Node) -> Self {
        let held = n.held_session();
        let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(200)))
            .unwrap();
        let hello =
            json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
        writeln!(s, "{hello}").unwrap();
        writeln!(s, "{}", json!({"req": {"cmd": "subscribe"}})).unwrap();
        std::mem::forget(held);
        let mut sub = Sub {
            lines: BufReader::new(s),
            seen: vec![],
        };
        sub.wait("subscription", T, |e| e["kind"] == "subscribed");
        sub
    }

    /// Reads events for at most `within` until one passes `f`.
    fn wait(&mut self, what: &str, within: Duration, f: impl Fn(&Value) -> bool) -> Value {
        if let Some(e) = self.seen.iter().find(|e| f(e)) {
            return e.clone();
        }
        let t = Instant::now();
        while t.elapsed() < within {
            let mut l = String::new();
            if let Ok(n) = self.lines.read_line(&mut l)
                && n > 0
                && let Ok(v) = serde_json::from_str::<Value>(&l)
                && v.get("event").is_some()
            {
                let e = v["event"].clone();
                self.seen.push(e.clone());
                if f(&e) {
                    return e;
                }
            }
        }
        panic!("timed out waiting for {what}; seen: {:?}", self.seen);
    }

    /// Reads events for `secs`.
    fn soak(&mut self, secs: u64) {
        let t = Instant::now();
        while t.elapsed() < Duration::from_secs(secs) {
            let mut l = String::new();
            if let Ok(n) = self.lines.read_line(&mut l)
                && n > 0
                && let Ok(v) = serde_json::from_str::<Value>(&l)
                && v.get("event").is_some()
            {
                self.seen.push(v["event"].clone());
            }
        }
    }

    /// The `message_stream` events read so far.
    fn streams(&self) -> Vec<&Value> {
        self.seen
            .iter()
            .filter(|e| e["kind"] == "message_stream")
            .collect()
    }

    /// The text the window would show for stream `id`: its deltas in order.
    fn text_of(&self, id: &str) -> String {
        self.streams()
            .iter()
            .filter(|e| e["stream_id"] == id && e["state"] == "streaming")
            .filter_map(|e| e["delta"].as_str())
            .collect()
    }
}

/// Both sides use the server.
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

/// Every blob the server ever stored, over all its mailboxes (each mailbox's counter only grows).
fn stored(server: &MbxServer) -> i64 {
    let db = rusqlite::Connection::open_with_flags(
        server.dir.path().join(antenna_server::STORE_FILE),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .unwrap();
    db.query_row(
        "SELECT COALESCE(SUM(next_seq - 1), 0) FROM mailbox",
        [],
        |r| r.get(0),
    )
    .unwrap()
}

fn live_open(n: &Node, contact: &str) -> Value {
    let r = ok(n, json!({"cmd": "live_open", "contact": contact}));
    assert_eq!(r["type"], "live", "{r}");
    r
}

fn append(n: &Node, id: &str, text: &str) -> Value {
    ok(n, json!({"cmd": "live_append", "id": id, "text": text}))
}

/// Alice and Bob at level 3 both ways, both on the server, Alice writing to Bob's mailbox; Bob subscribed.
fn pair_up(
    alice: &[&str],
    bob: &[&str],
) -> (LocalRelay, tempfile::TempDir, MbxServer, Node, Node, Sub) {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let server = MbxServer::start();
    let a = node(root.path(), &relay, "alice", alice);
    let b = node(root.path(), &relay, "bob", bob);
    mailboxes(&server, &[&a, &b]);
    pair(&a, &b, 3);
    writes_to(&a, "bob");
    writes_to(&b, "alice");
    let sb = Sub::open(&b);
    (relay, root, server, a, b, sb)
}

/// A program's reply grows at Bob as it is written and its final message takes its place; nothing of the stream was
/// ever stored by the server, and Bob keeps nothing of it after the final message.
#[test]
fn a_live_reply_grows_at_the_contact_and_its_final_message_replaces_it() {
    let (_relay, _root, server, a, b, mut sb) = pair_up(&[], &[]);
    let before = stored(&server);
    let o = live_open(&a, "bob");
    assert_eq!(
        (o["live"].as_bool(), o["outcome"].as_str()),
        (Some(true), Some("live")),
        "{o}"
    );
    let id = o["id"].as_str().unwrap().to_string();
    let words = "Here is the plan for tomorrow: we meet at nine at the station, then walk to the old bridge and \
                 have lunch by the river before the museum opens. ";
    for w in words.split_inclusive(' ').collect::<Vec<_>>().chunks(4) {
        assert_eq!(append(&a, &id, &w.concat())["outcome"], "live");
        std::thread::sleep(Duration::from_millis(120));
    }
    // What the scanner released (all but its held tail) reaches Bob in order
    let shown = |sb: &Sub| sb.text_of(&id);
    let t = Instant::now();
    while shown(&sb).len() + 60 < words.len() {
        assert!(
            t.elapsed() < Duration::from_secs(30),
            "bob saw {:?}",
            shown(&sb)
        );
        sb.soak(1);
    }
    assert!(
        words.starts_with(&shown(&sb)),
        "in order, nothing twice: {:?}",
        shown(&sb)
    );
    // A few more seconds of empty steps: still nothing stored
    sb.soak(3);
    let during = stored(&server) - before;
    let sent = ok(
        &a,
        json!({"cmd": "live_end", "id": id, "text": words.trim_end(), "wait_ms": 0}),
    );
    assert_eq!(sent["type"], "sent", "{sent}");
    let mid = sent["id"].as_str().unwrap().to_string();
    let fin = sb.wait("the final event", T, |e| {
        e["kind"] == "message_stream" && e["stream_id"] == id.as_str() && e["state"] == "final"
    });
    assert_eq!(
        fin["message_id"],
        mid.as_str(),
        "the final message names the bubble it replaces"
    );
    let msgs = b.json(&["history", "alice", "--limit", "50"])["messages"].clone();
    let texts: Vec<&str> = msgs
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["direction"] == "in" && m["kind"] == "text")
        .filter_map(|m| m["text"].as_str())
        .collect();
    assert_eq!(
        texts,
        vec![words.trim_end()],
        "only the final message is in the history"
    );
    assert!(
        ok(&b, json!({"cmd": "streams"}))["streams"]
            .as_array()
            .unwrap()
            .is_empty(),
        "bob keeps nothing of the stream"
    );
    // The server stored no frame: over these seconds at four frames a second, at least 20 went through it (a stray
    // summary or feature list of the two nodes may be stored meanwhile)
    assert!(during < 10, "blobs stored while the stream ran: {during}");
}

/// A token split across two pieces: the scanner holds its start, finds it with the rest, aborts the stream; Bob never
/// sees any of it and his bubble says it was held; the final message then waits for Alice's approval.
#[test]
fn a_secret_split_across_two_frames_is_never_shown_and_the_bubble_is_erased() {
    let (_relay, _root, _server, a, _b, mut sb) = pair_up(&[], &[]);
    let token = "ghp_0123456789abcdefghijABCDEFGHIJ0123";
    // `scan` checks with the same rules, nothing sent
    let s = ok(
        &a,
        json!({"cmd": "scan", "text": format!("the key is {token}")}),
    );
    assert!(!s["findings"].as_array().unwrap().is_empty(), "{s}");
    let s = ok(&a, json!({"cmd": "scan", "text": "nothing to see here"}));
    assert!(s["findings"].as_array().unwrap().is_empty(), "{s}");

    let id = live_open(&a, "bob")["id"].as_str().unwrap().to_string();
    let lead =
        "Sure, I set it up for you and checked that it works with the project. The access key is ";
    assert_eq!(
        append(&a, &id, &format!("{lead}{}", &token[..14]))["outcome"],
        "live"
    );
    sb.soak(3);
    let r = append(&a, &id, &format!("{} and that is all.", &token[14..]));
    assert_eq!(r["outcome"], "blocked", "{r}");
    assert!(!r["findings"].as_array().unwrap().is_empty());
    let held = sb.wait("the abort", T, |e| {
        e["kind"] == "message_stream"
            && e["stream_id"] == id.as_str()
            && e["state"] == "interrupted"
    });
    assert_eq!(held["reason"], "blocked", "{held}");
    assert_eq!(held["text"], "", "the bubble is erased");
    let shown = sb.text_of(&id);
    assert!(
        shown.starts_with("Sure, I set it up"),
        "the words before it were live: {shown:?}"
    );
    assert!(
        !shown.contains("ghp_"),
        "no part of the token was ever shown: {shown:?}"
    );
    // Nothing more after the abort
    sb.soak(2);
    assert_eq!(sb.text_of(&id), shown);
    let r = owner(
        &a,
        json!({"cmd": "live_end", "id": id, "text": format!("{lead}{token}"), "wait_ms": 0}),
    );
    assert_eq!(r["err"]["code"], "approval_required", "{r}");
}

/// Frames 3 to 8 are lost on the way (a sender that drops them): Bob sees the gap, asks for a resync, and the text
/// comes again as a snapshot, whole and in order.
#[test]
fn lost_frames_are_asked_for_again_and_come_as_a_snapshot() {
    let (_relay, _root, _server, a, _b, mut sb) =
        pair_up(&["--test-pairing-tamper", "live_drop"], &[]);
    let id = live_open(&a, "bob")["id"].as_str().unwrap().to_string();
    // Words that never make a run of twelve BIP-39 words (the scanner would hold that as a seed phrase)
    let text: String = (1..=40)
        .map(|i| format!("Antenna line {i:02} ok. "))
        .collect();
    assert_eq!(append(&a, &id, &text)["outcome"], "live");
    let t = Instant::now();
    while sb.text_of(&id).len() + 60 < text.len() {
        assert!(
            t.elapsed() < Duration::from_secs(40),
            "bob saw {} of {} bytes\nalice:\n{}",
            sb.text_of(&id).len(),
            text.len(),
            a.log()
        );
        sb.soak(1);
    }
    assert!(
        text.starts_with(&sb.text_of(&id)),
        "whole and in order: {:?}",
        sb.text_of(&id)
    );
    assert!(
        a.log().contains("live resync"),
        "bob asked for what he lacked:\n{}",
        a.log()
    );
}

/// A node without `live/1` (an older one) gets no frame: "typing…" while the reply is written, then the message.
#[test]
fn a_node_without_live_gets_typing_and_no_frames() {
    let (_relay, _root, _server, a, b, mut sb) = pair_up(&[], &["--test-hide-feature", "live/1"]);
    let o = live_open(&a, "bob");
    assert_eq!(
        (o["live"].as_bool(), o["outcome"].as_str()),
        (Some(false), Some("typing")),
        "{o}"
    );
    let id = o["id"].as_str().unwrap().to_string();
    assert_eq!(
        append(&a, &id, "Let me look that up for you. ")["outcome"],
        "typing"
    );
    let on = sb.wait("typing", T, |e| e["kind"] == "typing");
    assert_eq!(on["on"], true);
    sb.soak(3);
    let sent = ok(
        &a,
        json!({"cmd": "live_end", "id": id, "text": "Let me look that up for you. Found it.", "wait_ms": 0}),
    );
    assert_eq!(sent["type"], "sent");
    sb.wait("typing off", T, |e| {
        e["kind"] == "typing" && e["on"] == false
    });
    assert!(
        sb.streams().is_empty(),
        "no frame reached the old node: {:?}",
        sb.streams()
    );
    wait_until("the message", T, || {
        b.json(&["history", "alice", "--limit", "20"])["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["text"] == "Let me look that up for you. Found it.")
    });
}
