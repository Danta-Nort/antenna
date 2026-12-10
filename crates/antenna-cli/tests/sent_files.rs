// SPDX-License-Identifier: AGPL-3.0-only
//! The record of the files a node sent (D-222, CONTROL §14 "Sent files"), between real daemons: `files_sent` lists a
//! sent voice message, photo and video with what the node's own check found each one to be, the length it read from
//! the container, the window's own description (a waveform, a poster that `file_poster` gives back) and the contact's
//! answer, and lists them the same after the node restarts. A document is no media. The window draws every sent item
//! from this record, so a restart or a lost preview copy never turns one into a file row or a 0:00 voice message.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test sent_files`.

// The file check needs the worker sandbox (D-P-12); on other OSes it fails closed and files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use common::*;
use data_encoding::BASE64;
use serde_json::{Value, json};

/// The length of `voice.m4a` as its container says (2.090667 s, `ffprobe`).
const VOICE_MS: u64 = 2090;

/// The waveform the sending window describes the voice message with.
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

/// Shares `file` of the corpus (or `bytes`) from `a` to `to` as `name`: the `share_file` reply.
fn share(a: &Node, to: &str, root: &Path, name: &str, file: Option<&str>) -> Value {
    let p = root.join(name);
    match file {
        Some(f) => {
            std::fs::copy(corpus(f), &p).unwrap();
        }
        None => std::fs::write(&p, "minutes of the meeting\n").unwrap(),
    }
    let v = a.json(&["share", to, p.to_str().unwrap()]);
    assert_eq!(v["state"], "sent", "{v}");
    v
}

/// `files_sent` on `n`: the record of each sent file by its ID.
fn sent(n: &Node) -> Vec<Value> {
    let r = owner_raw(n, json!({"cmd": "files_sent"}));
    r["ok"]["files"]
        .as_array()
        .unwrap_or_else(|| panic!("files_sent: {r}"))
        .clone()
}

fn record(n: &Node, id: &str) -> Value {
    sent(n)
        .into_iter()
        .find(|f| f["id"] == id)
        .unwrap_or(Value::Null)
}

/// What every sent item is, from the record alone: the same before and after the restart.
fn looks(n: &Node, ids: &[&str]) -> Vec<(Value, Value, Value)> {
    ids.iter()
        .map(|id| {
            let f = record(n, id);
            (
                f["media_kind"].clone(),
                f["media"].clone(),
                f["state"].clone(),
            )
        })
        .collect()
}

#[test]
fn a_sent_file_keeps_what_it_is_its_length_waveform_poster_and_fate_through_a_restart() {
    let root = tempfile::tempdir().unwrap();
    let mut ns: Vec<Node> = ["alice", "bob"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::Local);
            x.start();
            x.init();
            x
        })
        .collect();
    let bob = ns.pop().unwrap();
    let mut alice = ns.pop().unwrap();
    pair(&alice, &bob, 3);
    alice.send("bob", "hello");
    wait_until("the first message", T, || !bob.inbox().is_empty());

    let voice = share(
        &alice,
        "bob",
        root.path(),
        "voice-20261205-101500.m4a",
        Some("voice.m4a"),
    );
    let photo = share(
        &alice,
        "bob",
        root.path(),
        "IMG_4101.jpeg",
        Some("poster.jpg"),
    );
    let video = share(
        &alice,
        "bob",
        root.path(),
        "IMG_4103.mov",
        Some("video-hdr.mov"),
    );
    let doc = share(&alice, "bob", root.path(), "minutes.txt", None);
    // The share's reply is already the record: what it is and, for a voice message, its length from the check
    assert_eq!(voice["media_kind"], "voice", "{voice}");
    assert_eq!(voice["media"]["duration_ms"], VOICE_MS, "{voice}");
    assert_eq!(photo["media_kind"], "photo", "{photo}");
    assert!(photo["media"].is_null(), "a photo has no length: {photo}");
    assert_eq!(video["media_kind"], "video", "{video}");
    assert!(
        video["media"]["duration_ms"]
            .as_u64()
            .is_some_and(|d| d > 0),
        "{video}"
    );
    assert!(doc["media_kind"].is_null(), "a document is no media: {doc}");
    let id = |v: &Value| v["id"].as_str().unwrap().to_string();
    let (voice, photo, video, doc) = (id(&voice), id(&photo), id(&video), id(&doc));

    let listed = sent(&alice);
    assert_eq!(listed.len(), 4, "{listed:?}");
    for f in &listed {
        assert_eq!(
            (f["direction"].as_str(), f["state"].as_str()),
            (Some("out"), Some("sent")),
            "{f}"
        );
        assert_eq!(f["contact"], "bob", "{f}");
        assert!(
            f["message_id"].as_str().is_some_and(|m| m.len() == 64),
            "{f}"
        );
    }
    assert!(
        owner_raw(&alice, json!({"cmd": "files_sent", "contact": "bob"}))["ok"]["files"]
            .as_array()
            .is_some_and(|v| v.len() == 4)
    );

    // The window describes what it sent: the voice message's waveform, the video's size and poster
    let d = owner_raw(
        &alice,
        json!({"cmd": "file_media", "id": voice, "width": 0, "height": 0, "duration_ms": VOICE_MS, "waveform": WAVE}),
    );
    assert!(d.get("ok").is_some(), "{d}");
    let poster = std::fs::read(corpus("poster.jpg")).unwrap();
    let d = owner_raw(
        &alice,
        json!({"cmd": "file_media", "id": video, "width": 1920, "height": 1080, "duration_ms": 2000,
               "poster_base64": BASE64.encode(&poster)}),
    );
    assert!(d.get("ok").is_some(), "{d}");
    let v = record(&alice, &voice);
    assert_eq!(v["media"]["waveform"], json!(WAVE), "{v}");
    assert_eq!(v["media"]["duration_ms"], VOICE_MS, "{v}");
    let v = record(&alice, &video);
    assert_eq!(
        (v["media"]["width"].as_u64(), v["media"]["poster"].as_bool()),
        (Some(1920), Some(true)),
        "{v}"
    );
    // The poster is the owner's own, given back as it was given
    let p = owner_raw(&alice, json!({"cmd": "file_poster", "id": video}));
    assert_eq!(
        BASE64
            .decode(p["ok"]["data_base64"].as_str().unwrap().as_bytes())
            .unwrap(),
        poster,
        "{p}"
    );
    let none = owner_raw(&alice, json!({"cmd": "file_poster", "id": photo}));
    assert_eq!(
        none["err"]["code"], "not_found",
        "no poster was given for the photo: {none}"
    );

    // The contact saves the photo: the record follows its answer
    wait_until("bob has the photo", Duration::from_secs(90), || {
        bob.json(&["files", "pending"])["files"]
            .as_array()
            .is_some_and(|v| {
                v.iter()
                    .any(|f| f["id"] == photo && f["state"] == "checked")
            })
    });
    let acc = bob.json(&["files", "accept", &photo]);
    assert_eq!(acc["state"], "accepted", "{acc}");
    wait_until(
        "alice's record of the photo says accepted",
        Duration::from_secs(60),
        || record(&alice, &photo)["state"] == "accepted",
    );
    let before = looks(&alice, &[&voice, &photo, &video, &doc]);
    assert_eq!(before[0].0, "voice");
    assert_eq!(before[1].2, "accepted");

    // A restart: the record is the same, nothing of it was memory
    alice.stop();
    alice.start();
    alice.unlock();
    assert_eq!(looks(&alice, &[&voice, &photo, &video, &doc]), before);
    let p = owner_raw(&alice, json!({"cmd": "file_poster", "id": video}));
    assert!(
        p["ok"]["data_base64"].is_string(),
        "the poster after the restart: {p}"
    );
}
