// SPDX-License-Identifier: AGPL-3.0-only
//! Note to Self between real daemons (PROTOCOL §33, CONTROL §46, D-196): a note is kept in the node's encrypted
//! database and listed after a restart; a file note is the daemon's own copy, with no check and no accept; a note goes
//! to the owner's own devices (contacts held at level 5 on both sides) and shows there in Note to Self, a file note's
//! file saved into the note's folder, while neither link's chat shows any of it; a contact below level 5 and a node
//! without `note/0` get none. A note's edit, the note it answers and its deletion reach every own device that takes
//! `note-change/0`; one without it keeps the note as written (D-216).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test notes`.

// The file check needs the worker sandbox (D-P-12); on other OSes it fails closed and files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    path::Path,
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

/// How long a test waits to be sure something did not happen.
const QUIET: Duration = Duration::from_secs(5);

fn node(root: &Path, name: &str, extra: &[&str]) -> Node {
    let mut x = Node::new(root, name, Net::Local);
    x.extra_args = extra.iter().map(|s| s.to_string()).collect();
    x.start();
    x.init();
    x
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

fn notes(n: &Node) -> Vec<Value> {
    let r = ok(n, json!({"cmd": "notes"}));
    assert_eq!(r["type"], "notes", "{r}");
    r["notes"].as_array().unwrap().clone()
}

fn history(n: &Node, contact: &str) -> Vec<Value> {
    ok(n, json!({"cmd": "history", "contact": contact}))["messages"]
        .as_array()
        .unwrap()
        .clone()
}

fn wait_until(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < timeout, "timeout waiting for {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// A small PNG (a real image the check knows), written to `path`.
fn png(path: &Path) -> String {
    const PNG: &[u8] = &[
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f,
        0x15, 0xc4, 0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8,
        0xcf, 0xc0, 0xf0, 0x1f, 0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0x00, 0x00,
        0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    ];
    std::fs::write(path, PNG).unwrap();
    path.to_string_lossy().into_owned()
}

/// One device, no other: a text note and a photo note are kept (the photo as the daemon's own copy, "saved" at once,
/// with no check and nothing waiting in Files), found by search, listed after a restart, and a note is deleted.
#[test]
fn notes_are_kept_on_this_device_and_survive_a_restart() {
    let root = tempfile::tempdir().unwrap();
    let mut a = node(root.path(), "alice", &[]);
    let r = ok(&a, json!({"cmd": "notes"}));
    assert_eq!(r["notes"], json!([]), "{r}");
    assert_eq!(r["devices"], 0, "{r}");

    let t = ok(
        &a,
        json!({"cmd": "note_add", "text": "Buy milk and https://example.com/list"}),
    );
    assert_eq!(t["type"], "note", "{t}");
    assert_eq!(t["kind"], "text");
    assert!(t.get("from").is_none(), "{t}");
    assert!(t.get("synced").is_none(), "no own devices: {t}");

    // The window's photo is a temporary file: the daemon keeps its own copy, so removing the source loses nothing
    let src = png(&root.path().join("IMG_0001.png"));
    let f = ok(&a, json!({"cmd": "note_file", "path": src}));
    std::fs::remove_file(&src).unwrap();
    assert_eq!(f["kind"], "file", "{f}");
    assert_eq!(f["file"]["name"], "IMG_0001.png");
    assert_eq!(f["file"]["mime"], "image/png");
    assert_eq!(f["file"]["state"], "saved", "{f}");
    let copy = f["file"]["path"].as_str().unwrap().to_string();
    assert!(copy.starts_with(a.dir.to_str().unwrap()), "{copy}");
    assert_eq!(std::fs::read(&copy).unwrap().len(), 70);
    // No check, no accept: nothing waits in Files
    let files = a.json(&["files", "pending", "--all"]);
    assert_eq!(files["files"], json!([]), "{files}");

    let empty = owner(&a, json!({"cmd": "note_add", "text": ""}));
    assert_eq!(empty["err"]["code"], "bad_request", "{empty}");

    let found = ok(&a, json!({"cmd": "notes", "query": "MILK"}));
    assert_eq!(found["notes"].as_array().unwrap().len(), 1, "{found}");
    assert_eq!(found["notes"][0]["id"], t["id"]);
    let found = ok(&a, json!({"cmd": "notes", "query": "img_0001"}));
    assert_eq!(found["notes"][0]["id"], f["id"], "{found}");

    a.stop();
    a.start();
    a.unlock();
    let list = notes(&a);
    assert_eq!(
        list.iter().map(|n| n["id"].clone()).collect::<Vec<_>>(),
        vec![t["id"].clone(), f["id"].clone()],
        "oldest first, after the restart"
    );
    assert_eq!(list[0]["text"], "Buy milk and https://example.com/list");
    assert_eq!(list[1]["file"]["state"], "saved");

    let d = ok(&a, json!({"cmd": "note_delete", "id": f["id"]}));
    assert_eq!(d["id"], f["id"]);
    assert!(!Path::new(&copy).exists(), "the copy goes with the note");
    assert_eq!(notes(&a).len(), 1);
    let gone = owner(&a, json!({"cmd": "note_delete", "id": f["id"]}));
    assert_eq!(gone["err"]["code"], "not_found", "{gone}");
}

/// Two own devices (level 5 both ways): a text note and a photo note written on A appear in B's Note to Self, the
/// photo saved into the note's folder by itself; one written on B appears on A. Neither link's chat shows a note,
/// its file or a receipt about it, and B's Files keep no file waiting.
#[test]
fn a_note_reaches_the_owners_other_device_and_no_chat() {
    let root = tempfile::tempdir().unwrap();
    let a = node(root.path(), "alice", &[]);
    let b = node(root.path(), "bob", &[]);
    pair(&a, &b, 5);
    a.send("bob", "hello");
    wait_until("the first message", T, || !b.inbox().is_empty());
    let before_a = history(&a, "bob").len();
    let before_b = history(&b, "alice").len();
    wait_until("the features", T, || {
        ok(&a, json!({"cmd": "notes"}))["devices"] == 1
    });

    let t = ok(
        &a,
        json!({"cmd": "note_add", "text": "Passport is in the blue folder"}),
    );
    assert_eq!(t["synced"], 1, "{t}");
    wait_until("the note on B", T, || {
        notes(&b).iter().any(|n| n["id"] == t["id"])
    });
    let on_b = notes(&b).into_iter().find(|n| n["id"] == t["id"]).unwrap();
    assert_eq!(on_b["text"], "Passport is in the blue folder");
    assert_eq!(on_b["from"], "alice", "{on_b}");
    assert_eq!(on_b["ts"], t["ts"]);

    let src = png(&root.path().join("receipt.png"));
    let f = ok(&a, json!({"cmd": "note_file", "path": src}));
    assert_eq!(f["synced"], 1, "{f}");
    wait_until("the photo note saved on B", Duration::from_secs(60), || {
        notes(&b)
            .iter()
            .any(|n| n["id"] == f["id"] && n["file"]["state"] == "saved")
    });
    let on_b = notes(&b).into_iter().find(|n| n["id"] == f["id"]).unwrap();
    assert_eq!(on_b["file"]["name"], "receipt.png", "{on_b}");
    assert_eq!(on_b["file"]["size"], 70);
    let saved = on_b["file"]["path"].as_str().unwrap();
    assert!(
        saved.starts_with(b.dir.to_str().unwrap()),
        "into the note's folder, not the link's: {saved}"
    );
    assert_eq!(std::fs::read(saved).unwrap(), std::fs::read(&src).unwrap());
    assert!(
        !b.links()
            .join("alice")
            .join("shared")
            .join("receipt.png")
            .exists(),
        "not into the link's folder"
    );

    // From B back to A
    let back = ok(&b, json!({"cmd": "note_add", "text": "From the phone"}));
    wait_until("B's note on A", T, || {
        notes(&a).iter().any(|n| n["id"] == back["id"])
    });

    // No line of either chat: no text, no file offer, no receipt about it
    std::thread::sleep(QUIET);
    let ha = history(&a, "bob");
    let hb = history(&b, "alice");
    assert_eq!(ha.len(), before_a, "A's chat with B: {ha:#?}");
    assert_eq!(hb.len(), before_b, "B's chat with A: {hb:#?}");
    assert_eq!(b.contact("alice")["unread"], 0);
    let pending = b.json(&["files", "pending"]);
    assert_eq!(pending["files"], json!([]), "{pending}");
}

/// A contact held at level 4 is not an own device: it gets no note, and a note it sends is not kept, even when it holds
/// this side at level 5. A node without `note/0` (an older build) gets none either. Negative control: with the level
/// check of `notes::apply_peer` loosened to level 4, this test fails at "kept from a contact at level 4".
#[test]
fn only_own_devices_that_take_notes_get_them() {
    let root = tempfile::tempdir().unwrap();
    let a = node(root.path(), "alice", &[]);
    let b = node(root.path(), "bob", &[]);
    let c = node(root.path(), "carol", &["--test-hide-feature", "note/0"]);
    pair(&a, &b, 4);
    pair(&a, &c, 5);
    // Bob calls Alice his own device; Alice keeps Bob at 4
    b.owner_json(&["trust", "alice", "5", "--yes"]);
    a.send("bob", "hello");
    a.send("carol", "hello");
    wait_until("the first messages", T, || {
        !b.inbox().is_empty() && !c.inbox().is_empty()
    });
    b.send("alice", "hi");
    wait_until("bob's message", T, || !a.inbox().is_empty());
    let r = ok(&a, json!({"cmd": "notes"}));
    assert_eq!(
        r["devices"], 0,
        "bob is at level 4 here, carol has no note/0: {r}"
    );
    let t = ok(&a, json!({"cmd": "note_add", "text": "private"}));
    assert!(t.get("synced").is_none(), "{t}");
    wait_until("bob's own devices", T, || {
        ok(&b, json!({"cmd": "notes"}))["devices"] == 1
    });
    let theirs = ok(&b, json!({"cmd": "note_add", "text": "not for alice"}));
    assert_eq!(
        theirs["synced"], 1,
        "bob sends it: he holds alice at 5 {theirs}"
    );
    std::thread::sleep(QUIET);
    assert!(
        notes(&b).iter().all(|n| n["id"] != t["id"]),
        "sent to a contact at level 4"
    );
    assert!(
        notes(&a).iter().all(|n| n["id"] != theirs["id"]),
        "kept from a contact at level 4"
    );
    assert_eq!(notes(&a).len(), 1);
    assert!(notes(&c).is_empty());
    // Nothing of it shows in the chat either: the note is a service message
    assert!(
        history(&a, "bob")
            .iter()
            .all(|m| m["text"] != "not for alice")
    );
}

/// D-216: an edit on A shows on B, marked edited; a note B writes in answer to it carries the quote on A; a deletion on
/// B removes the note, and a file note's copy, on A. An own device without `note-change/0` (Carol, an older build)
/// keeps the note as written and gets none of the changes. None of it is a line of a chat. Negative control: with
/// `takes_note_changes` answering false, no change is sent and this test fails at "the edit on B".
#[test]
fn a_notes_edit_quote_and_deletion_reach_every_own_device() {
    let root = tempfile::tempdir().unwrap();
    let a = node(root.path(), "alice", &[]);
    let b = node(root.path(), "bob", &[]);
    let c = node(
        root.path(),
        "carol",
        &["--test-hide-feature", "note-change/0"],
    );
    pair(&a, &b, 5);
    pair(&a, &c, 5);
    a.send("bob", "hello");
    a.send("carol", "hello");
    wait_until("the first messages", T, || {
        !b.inbox().is_empty() && !c.inbox().is_empty()
    });
    let before_b = history(&b, "alice").len();
    wait_until("the features", T, || {
        ok(&a, json!({"cmd": "notes"}))["devices"] == 2
    });
    assert_eq!(ok(&a, json!({"cmd": "notes"}))["changes"], true);

    let t = ok(&a, json!({"cmd": "note_add", "text": "Buy milk"}));
    let id = t["id"].as_str().unwrap().to_string();
    for n in [&b, &c] {
        wait_until(&format!("the note on {}", n.name), T, || {
            notes(n).iter().any(|x| x["id"] == id.as_str())
        });
    }

    // An edit on A
    let e = ok(
        &a,
        json!({"cmd": "note_edit", "id": id, "text": "Buy oat milk"}),
    );
    assert_eq!(e["text"], "Buy oat milk", "{e}");
    assert!(e["edited_ms"].is_u64(), "{e}");
    wait_until("the edit on B", T, || {
        notes(&b).iter().any(|x| {
            x["id"] == id.as_str() && x["text"] == "Buy oat milk" && x["edited_ms"].is_u64()
        })
    });

    // B answers it: the quote reaches A
    let r = ok(
        &b,
        json!({"cmd": "note_add", "text": "Done", "reply_to": id}),
    );
    assert_eq!(r["reply"]["id"], id.as_str(), "{r}");
    assert_eq!(r["reply"]["found"], true, "{r}");
    wait_until("the quote on A", T, || {
        notes(&a).iter().any(|x| {
            x["id"] == r["id"]
                && x["reply"]["id"] == id.as_str()
                && x["reply"]["snippet"] == "Buy oat milk"
        })
    });

    // A file note, deleted on B: gone on A with its copy
    let src = png(&root.path().join("ticket.png"));
    let f = ok(&a, json!({"cmd": "note_file", "path": src}));
    let copy = f["file"]["path"].as_str().unwrap().to_string();
    wait_until("the file note saved on B", Duration::from_secs(60), || {
        notes(&b)
            .iter()
            .any(|n| n["id"] == f["id"] && n["file"]["state"] == "saved")
    });
    ok(&b, json!({"cmd": "note_delete", "id": f["id"]}));
    wait_until("the file note gone on A", T, || {
        notes(&a).iter().all(|n| n["id"] != f["id"])
    });
    assert!(!Path::new(&copy).exists(), "A's copy of the file goes too");

    // B deletes the first note: gone on A, and the quote of it keeps only its start
    ok(&b, json!({"cmd": "note_delete", "id": id}));
    wait_until("the deletion on A", T, || {
        notes(&a).iter().all(|n| n["id"] != id.as_str())
    });
    let answer = notes(&a).into_iter().find(|n| n["id"] == r["id"]).unwrap();
    assert_eq!(answer["reply"]["found"], false, "{answer}");

    // Carol (no note-change/0) keeps the note as written, never edited
    std::thread::sleep(QUIET);
    let on_c = notes(&c);
    let first = on_c.iter().find(|n| n["id"] == id.as_str()).unwrap();
    assert_eq!(first["text"], "Buy milk", "{first}");
    assert!(first.get("edited_ms").is_none(), "{first}");
    // No line of the chat on B
    assert_eq!(history(&b, "alice").len(), before_b);
}
