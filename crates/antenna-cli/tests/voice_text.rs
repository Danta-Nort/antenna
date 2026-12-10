// SPDX-License-Identifier: AGPL-3.0-only
//! A voice message's transcript (PROTOCOL §27.5, D-223), between real daemons:
//! - a node with `media-text/0` shows the words with the voice message's length and waveform;
//! - a node without it (an older build) gets the same description without the words, and no error anywhere;
//! - a transcript in which the secret scanner finds something never leaves the sender (the voice message's description
//!   still goes). Negative control: with the scan in `media_info::scanned` disabled, the last test fails at "no words".
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test voice_text`.

// The file check needs the worker sandbox (D-P-12); on other OSes it fails closed and files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

const VOICE_MS: u64 = 2090;
const WAVE: &[u8] = &[0, 40, 255, 12, 90, 180, 30];

fn corpus(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn file(n: &Node, id: &str) -> Value {
    n.json(&["files", "pending", "--all"])["files"]
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["id"] == id)
        .cloned()
        .unwrap_or(Value::Null)
}

/// One owner request over the control socket in a held owner session, as the window sends it: the reply line.
fn owner_raw(n: &Node, req: Value) -> Value {
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}\n{}", json!({ "req": req })).unwrap();
    for l in BufReader::new(s).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            return v;
        }
    }
    panic!("no reply to {req}");
}

/// What the sending window does after `share_file` with the experimental flag on (`FilesMixin.sendVoice`).
fn describe(a: &Node, id: &str, text: &str) -> Value {
    owner_raw(
        a,
        json!({"cmd": "file_media", "id": id, "width": 0, "height": 0, "duration_ms": VOICE_MS,
               "waveform": WAVE, "transcript": {"text": text, "lang": "en-US"}}),
    )
}

fn share_voice(a: &Node, to: &str, root: &Path, name: &str) -> String {
    let p = root.join(name);
    std::fs::copy(corpus("voice.m4a"), &p).unwrap();
    let v = a.json(&["share", to, p.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    v["id"].as_str().unwrap().to_string()
}

fn node(root: &Path, name: &str, hide_text: bool) -> Node {
    let mut n = Node::new(root, name, Net::Local);
    if hide_text {
        n.extra_args = vec!["--test-hide-feature".into(), "media-text/0".into()];
    }
    n.start();
    n.init();
    n
}

/// The words reach a node with `media-text/0`; a node without it gets the length and waveform without them, and the
/// sender is told so. On the base commit the request's `transcript` field was refused as unknown.
#[test]
fn a_transcript_reaches_a_node_that_reads_it_and_an_older_node_gets_the_voice_message_alone() {
    let root = tempfile::tempdir().unwrap();
    let alice = node(root.path(), "alice", false);
    let bob = node(root.path(), "bob", false);
    let carol = node(root.path(), "carol", true);
    pair(&alice, &bob, 3);
    pair(&alice, &carol, 3);
    for n in [&bob, &carol] {
        alice.send(&n.name, "a voice message follows");
        wait_until("the first message", T, || !n.inbox().is_empty());
    }
    let said = "See you at six by the north entrance";

    let id = share_voice(&alice, "bob", root.path(), "voice-20261205-090000.m4a");
    let d = describe(&alice, &id, said);
    assert_eq!(
        (&d["ok"]["sent"], &d["ok"]["transcript"]),
        (&json!(true), &json!("sent")),
        "{d}"
    );
    let mut f = Value::Null;
    wait_until(
        "bob's record with the words",
        Duration::from_secs(60),
        || {
            f = file(&bob, &id);
            f["media"]["transcript"]["text"] == said
        },
    );
    assert_eq!(f["media"]["transcript"]["lang"], "en-US", "{f}");
    assert_eq!(f["media"]["waveform"], json!(WAVE), "{f}");
    assert_eq!(f["media"]["duration_ms"], VOICE_MS, "{f}");

    // carol's node is of a build before `media-text/0`
    let id = share_voice(&alice, "carol", root.path(), "voice-20261205-090100.m4a");
    let d = describe(&alice, &id, said);
    assert_eq!(
        (&d["ok"]["sent"], &d["ok"]["transcript"]),
        (&json!(true), &json!("not_taken")),
        "{d}"
    );
    let mut f = Value::Null;
    wait_until("carol's record described", Duration::from_secs(60), || {
        f = file(&carol, &id);
        f["media"]["waveform"] == json!(WAVE)
    });
    assert!(f["media"]["transcript"].is_null(), "{f}");
    assert_eq!(f["media"]["duration_ms"], VOICE_MS, "{f}");
    // carol's node refused nothing from alice: the description arrived, and a message after it arrives too
    alice.send("carol", "after the voice message");
    wait_until("the message after it", T, || {
        carol
            .inbox()
            .iter()
            .any(|m| m["text"] == "after the voice message")
    });
}

/// A transcript in which the scanner finds a secret never leaves the sender: the reply says `secret`, the contact gets
/// the length and waveform and no words, and the sender's own history holds no trace of them either.
#[test]
fn a_transcript_with_a_secret_is_never_sent() {
    let root = tempfile::tempdir().unwrap();
    let alice = node(root.path(), "alice", false);
    let bob = node(root.path(), "bob", false);
    pair(&alice, &bob, 3);
    alice.send("bob", "hello");
    wait_until("the first message", T, || !bob.inbox().is_empty());

    let id = share_voice(&alice, "bob", root.path(), "voice-20261205-090200.m4a");
    let d = describe(&alice, &id, "the key is AKIAIOSFODNN7EXAMPLE");
    assert_eq!(
        (&d["ok"]["sent"], &d["ok"]["transcript"]),
        (&json!(true), &json!("secret")),
        "{d}"
    );
    let mut f = Value::Null;
    wait_until("bob's record described", Duration::from_secs(60), || {
        f = file(&bob, &id);
        f["media"]["waveform"] == json!(WAVE)
    });
    assert!(f["media"]["transcript"].is_null(), "no words: {f}");
    // Nothing of it in the sender's own history either (its line names only the description)
    let h = alice.json(&["history", "bob"]).to_string();
    assert!(!h.contains("AKIAIOSFODNN7EXAMPLE"), "{h}");
}
