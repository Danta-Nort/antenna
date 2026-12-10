// SPDX-License-Identifier: AGPL-3.0-only
//! Reactions between two real daemons (PROTOCOL §32, CONTROL §47, D-195): a reaction reaches the other side under its
//! message and follows a change and a removal; one per person per message; a reaction to a message the receiver does
//! not have is refused there; a node without `react/0` gets nothing; the reactions never become lines of either chat.
//! That an agent's key cannot react is the unit test `agentid::tests::only_the_link_root_reacts`, and that no agent
//! has the command is in `agents.rs`.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test reactions`.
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
const HEART: &str = "\u{2764}\u{FE0F}";
const THUMB: &str = "\u{1F44D}";

/// Nodes on a local relay (a new person comes in at trust level 2, which works only through a relay, SPEC §4), each
/// with its own extra daemon options.
fn nodes(root: &std::path::Path, relay: &LocalRelay, names: &[(&str, &[&str])]) -> Vec<Node> {
    names
        .iter()
        .map(|(n, args)| {
            let mut x = Node::new(root, n, Net::LocalRelay(relay.url.clone()));
            x.extra_args = args.iter().map(|a| a.to_string()).collect();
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

fn react(n: &Node, contact: &str, id: &str, emoji: Option<&str>) -> Value {
    owner(
        n,
        json!({"cmd": "react", "contact": contact, "id": id, "emoji": emoji}),
    )
}

fn history(n: &Node, contact: &str) -> Vec<Value> {
    ok(n, json!({"cmd": "history", "contact": contact}))["messages"]
        .as_array()
        .unwrap()
        .clone()
}

/// The reactions under the message [id] in [n]'s history with [contact], as `(emoji, mine)`.
fn under(n: &Node, contact: &str, id: &str) -> Vec<(String, bool)> {
    history(n, contact)
        .into_iter()
        .find(|m| m["id"] == id)
        .unwrap_or_else(|| panic!("no message {id}"))["reactions"]
        .as_array()
        .cloned()
        .unwrap_or_default()
        .iter()
        .map(|r| {
            (
                r["emoji"].as_str().unwrap().to_string(),
                r["mine"].as_bool().unwrap_or(false),
            )
        })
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

/// Bob writes; Alice puts ❤️ under it, changes it to 👍 and takes it back; Bob answers 👍 too, which makes two. Each
/// step reaches the other side's history and its subscription; neither chat ever shows a line for a reaction.
#[test]
fn a_reaction_crosses_is_replaced_and_goes_away() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &relay, &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    let sent = b.send("alice", "hello Alice");
    let id = sent["id"].as_str().unwrap().to_string();
    wait_until("the message reaches alice", || {
        history(a, "bob").iter().any(|m| m["id"] == id.as_str())
    });
    // The window's checks: one emoji, a message of this chat
    let r = react(a, "bob", &id, Some("yes"));
    assert_eq!(r["err"]["code"], "bad_request", "{r}");
    let r = react(a, "bob", &"00".repeat(32), Some(HEART));
    assert_eq!(r["err"]["code"], "not_found", "{r}");

    let mut sb = Sub::open(b);
    let r = ok(
        a,
        json!({"cmd": "react", "contact": "bob", "id": id, "emoji": HEART}),
    );
    assert_eq!(r["type"], "reactions", "{r}");
    assert_eq!(r["reactions"], json!([{"emoji": HEART, "mine": true}]));
    let ev = sb
        .wait("reactions", T, |e| e["id"] == id.as_str())
        .expect("bob hears the reaction");
    assert_eq!(ev["reactions"], json!([{"emoji": HEART}]));
    assert_eq!(ev["contact"], "alice");
    assert_eq!(under(b, "alice", &id), vec![(HEART.into(), false)]);

    // Replaced: one reaction per person
    ok(
        a,
        json!({"cmd": "react", "contact": "bob", "id": id, "emoji": THUMB}),
    );
    wait_until("bob sees 👍 instead of ❤️", || {
        under(b, "alice", &id) == vec![(THUMB.into(), false)]
    });
    // Bob chooses the same: two people under one emoji
    ok(
        b,
        json!({"cmd": "react", "contact": "alice", "id": id, "emoji": THUMB}),
    );
    wait_until("alice sees both", || {
        under(a, "bob", &id) == vec![(THUMB.into(), false), (THUMB.into(), true)]
    });
    // Taken back
    ok(
        a,
        json!({"cmd": "react", "contact": "bob", "id": id, "emoji": null}),
    );
    wait_until("alice's reaction is gone at bob's", || {
        under(b, "alice", &id) == vec![(THUMB.into(), true)]
    });
    assert_eq!(under(a, "bob", &id), vec![(THUMB.into(), false)]);
    // Statuses of a message, never lines of the chat
    for (n, c) in [(a, "bob"), (b, "alice")] {
        let h = history(n, c);
        assert!(h.iter().all(|m| m["kind"] == "text"), "{h:?}");
    }
}

/// A sender that skips its own check reacts to a message nobody has: the receiver refuses it (the sender's queue
/// marks it failed) and keeps taking good ones.
///
/// Negative control (seen failing once): with `reactions::check_incoming` returning `Ok` always, Bob took it and
/// Alice heard `delivered`.
#[test]
fn a_reaction_to_an_unknown_message_is_refused() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &relay,
        &[
            ("alice", &["--test-pairing-tamper", "react_anyway"]),
            ("bob", &[]),
        ],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    let sent = b.send("alice", "a real one");
    let id = sent["id"].as_str().unwrap().to_string();
    wait_until("the message reaches alice", || {
        history(a, "bob").iter().any(|m| m["id"] == id.as_str())
    });
    let mut sa = Sub::open(a);
    ok(
        a,
        json!({"cmd": "react", "contact": "bob", "id": "ab".repeat(32), "emoji": HEART}),
    );
    let ev = sa
        .wait("message_status", Duration::from_secs(30), |e| {
            e["status"] == "failed" || e["status"] == "delivered"
        })
        .expect("alice hears what became of it");
    assert_eq!(ev["status"], "failed", "bob refused it: {ev}");
    ok(
        a,
        json!({"cmd": "react", "contact": "bob", "id": id, "emoji": THUMB}),
    );
    wait_until("a good reaction still goes", || {
        under(b, "alice", &id) == vec![(THUMB.into(), false)]
    });
}

/// A node that does not announce `react/0` (an older one) gets nothing: the sender refuses at once.
#[test]
fn a_node_without_reactions_gets_nothing() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &relay,
        &[("alice", &[]), ("bob", &["--test-hide-feature", "react/0"])],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 2);
    let sent = b.send("alice", "from an older node");
    let id = sent["id"].as_str().unwrap().to_string();
    wait_until("the message reaches alice", || {
        history(a, "bob").iter().any(|m| m["id"] == id.as_str())
    });
    let r = react(a, "bob", &id, Some(HEART));
    assert_eq!(r["err"]["code"], "forbidden", "{r}");
    assert!(under(a, "bob", &id).is_empty());
    std::thread::sleep(Duration::from_secs(2));
    assert!(under(b, "alice", &id).is_empty());
}
