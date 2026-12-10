// SPDX-License-Identifier: AGPL-3.0-only
//! Reply, forward, edit and delete between real daemons (PROTOCOL §34, CONTROL §49, D-215), on both sides of a chat and
//! of a group: the receiver sees the quote, the forward mark, the new text and the deletion; a contact cannot delete
//! someone else's message (a sender that skips its own checks is refused by the receiver); a node without
//! `msg-actions/0` gets a plain message and no edit; an agent edits and deletes only its own messages. The rule itself
//! is the unit test `msgactions::tests::only_the_author_edits_or_deletes`. A received file goes on without being saved
//! once its check passed it clean, and only then (D-216).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test msg_actions`.
#![cfg(unix)]

mod common;

use std::{
    io::{BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

const T: Duration = Duration::from_secs(30);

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

/// One owner request (x-control/9) with a held session: the final line.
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

/// One agent request with a token: the final line.
fn agent(n: &Node, token: &str, req: Value) -> Value {
    let mut s = UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = json!({"hello": {"proto": "x-control/9", "role": "agent", "token": token}});
    s.write_all(format!("{hello}\n{}\n", json!({ "req": req })).as_bytes())
        .unwrap();
    s.shutdown(std::net::Shutdown::Write).unwrap();
    let mut out = String::new();
    s.read_to_string(&mut out).unwrap();
    out.lines()
        .map(|l| serde_json::from_str::<Value>(l).unwrap())
        .find(|v| v.get("ok").is_some() || v.get("err").is_some())
        .unwrap_or_else(|| panic!("no reply: {out}"))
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

fn history(n: &Node, contact: &str) -> Vec<Value> {
    ok(n, json!({"cmd": "history", "contact": contact}))["messages"]
        .as_array()
        .unwrap()
        .clone()
}

fn item(n: &Node, contact: &str, id: &str) -> Option<Value> {
    history(n, contact).into_iter().find(|m| m["id"] == id)
}

fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < T, "timeout waiting for {what}");
        std::thread::sleep(Duration::from_millis(150));
    }
}

fn sent_id(v: &Value) -> String {
    v["id"]
        .as_str()
        .unwrap_or_else(|| panic!("no id: {v}"))
        .to_string()
}

/// Bob writes; Alice answers with a quote, Bob edits his text and the quote follows, Alice forwards it to Carol, Bob
/// deletes his message for everyone and Alice deletes one for herself. Each step on both sides.
#[test]
fn reply_edit_forward_and_delete_cross_a_chat() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &relay,
        &[("alice", &[]), ("bob", &[]), ("carol", &[])],
    );
    let (a, b, c) = (&ns[0], &ns[1], &ns[2]);
    pair(a, b, 3);
    pair(a, c, 3);
    let q = sent_id(&b.send("alice", "lunch at noon?"));
    wait_until("the question reaches alice", || {
        item(a, "bob", &q).is_some()
    });

    // A reply: the quote on both sides, this node's own copy of the text
    let r = ok(
        a,
        json!({"cmd": "send", "contact": "bob", "text": "yes", "wait_ms": 0, "reply_to": q}),
    );
    let rid = sent_id(&r);
    let mine = item(a, "bob", &rid).unwrap();
    assert_eq!(mine["reply"]["id"], q.as_str(), "{mine}");
    assert_eq!(mine["reply"]["snippet"], "lunch at noon?");
    assert_eq!(mine["reply"]["found"], true);
    wait_until("bob sees the quote", || {
        item(b, "alice", &rid)
            .is_some_and(|m| m["reply"]["id"] == q.as_str() && m["reply"]["own"] == true)
    });
    // `reply_to` names a message of this chat
    let bad = owner(
        a,
        json!({"cmd": "send", "contact": "bob", "text": "x", "wait_ms": 0, "reply_to": "00".repeat(32)}),
    );
    assert_eq!(bad["err"]["code"], "not_found", "{bad}");

    // An edit: only the author's own; the receiver shows the new text and the quote follows it
    let e = owner(
        a,
        json!({"cmd": "message_edit", "contact": "bob", "id": q, "text": "hacked"}),
    );
    assert_eq!(
        e["err"]["code"], "not_found",
        "alice edits bob's message: {e}"
    );
    let e = ok(
        b,
        json!({"cmd": "message_edit", "contact": "alice", "id": q, "text": "lunch at one?"}),
    );
    assert_eq!(e["type"], "message_changed", "{e}");
    assert_eq!(e["text"], "lunch at one?");
    wait_until("alice sees the edit", || {
        item(a, "bob", &q).is_some_and(|m| m["text"] == "lunch at one?" && m["edited_ms"].is_u64())
    });
    assert_eq!(
        item(a, "bob", &rid).unwrap()["reply"]["snippet"],
        "lunch at one?"
    );
    // Edits are not lines of the chat
    assert!(history(a, "bob").iter().all(|m| m["kind"] == "text"));

    // A forward: a new message at Carol's, marked, without who wrote it
    let f = ok(
        a,
        json!({"cmd": "forward", "contact": "bob", "id": q, "to_contact": "carol"}),
    );
    assert_eq!(f["type"], "forwarded", "{f}");
    let fid = sent_id(&f);
    wait_until("carol gets the forward", || {
        item(c, "alice", &fid)
            .is_some_and(|m| m["text"] == "lunch at one?" && m["forwarded"] == true)
    });
    let fw = item(c, "alice", &fid).unwrap();
    assert!(
        fw["via_agent"].is_null() && fw.get("reply").is_none(),
        "{fw}"
    );
    assert_eq!(item(a, "carol", &fid).unwrap()["forwarded"], true);

    // Deleted for everyone: Bob's own only; Alice's view erases it, and the quote of it goes empty
    let d = owner(
        a,
        json!({"cmd": "message_delete", "contact": "bob", "id": q, "everyone": true}),
    );
    assert_eq!(
        d["err"]["code"], "not_found",
        "alice deletes bob's message for everyone: {d}"
    );
    ok(
        b,
        json!({"cmd": "message_delete", "contact": "alice", "id": q, "everyone": true}),
    );
    wait_until("alice sees the deletion", || {
        item(a, "bob", &q).is_some_and(|m| m["deleted"] == true && m["text"] == "")
    });
    let quote = item(a, "bob", &rid).unwrap()["reply"].clone();
    assert_eq!(quote["snippet"], "", "{quote}");
    assert!(quote.get("found").is_none(), "{quote}");
    assert_eq!(item(b, "alice", &q).unwrap()["deleted"], true);
    let e = owner(
        b,
        json!({"cmd": "message_edit", "contact": "alice", "id": q, "text": "again"}),
    );
    assert_eq!(
        e["err"]["code"], "forbidden",
        "a deleted message is not edited: {e}"
    );

    // Deleted for me: only here
    ok(
        a,
        json!({"cmd": "message_delete", "contact": "bob", "id": rid}),
    );
    assert!(item(a, "bob", &rid).is_none());
    std::thread::sleep(Duration::from_secs(1));
    assert!(
        item(b, "alice", &rid).is_some(),
        "deleting for me sends nothing"
    );
}

/// A sender that skips its own checks deletes and edits its contact's message: the receiver refuses both (the
/// sender's queue marks them failed) and the message stays as it was.
///
/// Negative control (seen failing once): with the `whose` rule of `msgactions::allowed` removed, Bob took the forged
/// deletion and Alice heard `delivered`.
#[test]
fn a_contact_cannot_delete_or_edit_someone_elses_message() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &relay,
        &[
            ("alice", &["--test-pairing-tamper", "act_anyway"]),
            ("bob", &[]),
        ],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    let id = sent_id(&b.send("alice", "mine to keep"));
    wait_until("the message reaches alice", || {
        item(a, "bob", &id).is_some()
    });
    let mut sa = Sub::open(a);
    ok(
        a,
        json!({"cmd": "message_delete", "contact": "bob", "id": id, "everyone": true}),
    );
    ok(
        a,
        json!({"cmd": "message_edit", "contact": "bob", "id": id, "text": "forged"}),
    );
    for _ in 0..2 {
        let ev = sa
            .wait("message_status", T, |e| {
                e["status"] == "failed" || e["status"] == "delivered"
            })
            .expect("alice hears what became of her actions");
        assert_eq!(ev["status"], "failed", "bob refused it: {ev}");
    }
    let mine = item(b, "alice", &id).unwrap();
    assert_eq!(mine["text"], "mine to keep", "{mine}");
    assert!(
        mine.get("deleted").is_none() && mine.get("edited_ms").is_none(),
        "{mine}"
    );
    // A good action still goes: Bob deletes it himself
    ok(
        b,
        json!({"cmd": "message_delete", "contact": "alice", "id": id, "everyone": true}),
    );
    wait_until("alice sees bob's own deletion", || {
        item(a, "bob", &id).is_some_and(|m| m["deleted"] == true)
    });
}

/// A node without `msg-actions/0` (an older one) gets a reply or a forward as a plain message, and nothing of an edit
/// or a deletion: the sender answers `forbidden`.
#[test]
fn an_older_node_gets_plain_messages_and_no_edits() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &relay,
        &[
            ("alice", &[]),
            ("bob", &["--test-hide-feature", "msg-actions/0"]),
        ],
    );
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 3);
    let q = sent_id(&b.send("alice", "old node here"));
    wait_until("the message reaches alice", || item(a, "bob", &q).is_some());
    let r = ok(
        a,
        json!({"cmd": "send", "contact": "bob", "text": "answer", "wait_ms": 0, "reply_to": q}),
    );
    let rid = sent_id(&r);
    wait_until("bob gets a plain message", || {
        item(b, "alice", &rid).is_some_and(|m| m["text"] == "answer")
    });
    assert!(item(b, "alice", &rid).unwrap().get("reply").is_none());
    // Alice keeps her own quote
    assert_eq!(item(a, "bob", &rid).unwrap()["reply"]["id"], q.as_str());
    let e = owner(
        a,
        json!({"cmd": "message_edit", "contact": "bob", "id": rid, "text": "answer!"}),
    );
    assert_eq!(e["err"]["code"], "forbidden", "{e}");
    let d = owner(
        a,
        json!({"cmd": "message_delete", "contact": "bob", "id": rid, "everyone": true}),
    );
    assert_eq!(d["err"]["code"], "forbidden", "{d}");
}

/// An agent replies, edits and deletes its own message; it cannot edit or delete its owner's, and it has no group or
/// "delete for me" command.
#[test]
fn an_agent_changes_only_its_own_messages() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &relay, &[("alice", &[]), ("bob", &[])]);
    let (a, b) = (&ns[0], &ns[1]);
    pair(a, b, 4);
    let tok = a.agent_add("helper", &["--local-level", "0"]);
    let owners = sent_id(&a.send("bob", "from the person"));
    let q = sent_id(&b.send("alice", "question for the helper"));
    wait_until("the question reaches alice", || {
        item(a, "bob", &q).is_some()
    });
    let s = agent(
        a,
        &tok,
        json!({"cmd": "send", "contact": "bob", "text": "draft", "wait_ms": 0, "to": "person", "reply_to": q}),
    );
    let aid = sent_id(&s["ok"]);
    wait_until("bob sees the agent's quote", || {
        item(b, "alice", &aid).is_some_and(|m| m["reply"]["id"] == q.as_str())
    });
    // Its own: edited, then deleted
    let e = agent(
        a,
        &tok,
        json!({"cmd": "message_edit", "contact": "bob", "id": aid, "text": "final"}),
    );
    assert!(e.get("ok").is_some(), "{e}");
    wait_until("bob sees the agent's edit", || {
        item(b, "alice", &aid).is_some_and(|m| m["text"] == "final")
    });
    // The person's: neither
    let e = agent(
        a,
        &tok,
        json!({"cmd": "message_edit", "contact": "bob", "id": owners, "text": "x"}),
    );
    assert_eq!(e["err"]["code"], "forbidden", "{e}");
    let d = agent(
        a,
        &tok,
        json!({"cmd": "message_delete", "contact": "bob", "id": owners}),
    );
    assert_eq!(d["err"]["code"], "forbidden", "{d}");
    // Not an agent's: the contact's message, groups, delete for me
    let d = agent(
        a,
        &tok,
        json!({"cmd": "message_delete", "contact": "bob", "id": q}),
    );
    assert_eq!(d["err"]["code"], "not_found", "{d}");
    let g = agent(
        a,
        &tok,
        json!({"cmd": "message_delete", "group": "00112233", "id": q}),
    );
    assert_eq!(g["err"]["code"], "bad_request", "{g}");
    let d = agent(
        a,
        &tok,
        json!({"cmd": "message_delete", "contact": "bob", "id": aid}),
    );
    assert!(d.get("ok").is_some(), "{d}");
    wait_until("bob sees the agent's deletion", || {
        item(b, "alice", &aid).is_some_and(|m| m["deleted"] == true)
    });
    assert!(item(b, "alice", &owners).unwrap().get("deleted").is_none());
}

fn group_messages(n: &Node, gid: &str) -> Vec<Value> {
    ok(
        n,
        json!({"cmd": "group_messages", "group": gid, "limit": 100}),
    )["messages"]
        .as_array()
        .unwrap()
        .clone()
}

fn group_item(n: &Node, gid: &str, id: &str) -> Option<Value> {
    group_messages(n, gid).into_iter().find(|m| m["id"] == id)
}

/// In a group of three (Bob and Carol reach each other through Alice): a reply, an edit, a deletion and a forward,
/// seen by every member; a member cannot delete another's message.
#[test]
fn reply_edit_forward_and_delete_in_a_group() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &relay,
        &[("alice", &[]), ("bob", &[]), ("carol", &[])],
    );
    let (a, b, c) = (&ns[0], &ns[1], &ns[2]);
    pair(a, b, 3);
    pair(a, c, 3);
    let g = ok(a, json!({"cmd": "group_create", "name": "Family"}));
    let gid = g["group_id"].as_str().unwrap().to_string();
    for who in ["bob", "carol"] {
        wait_until(&format!("alice invites {who}"), || {
            owner(
                a,
                json!({"cmd": "group_invite", "group": gid, "contact": who}),
            )
            .get("ok")
            .is_some()
        });
    }
    for n in [b, c] {
        wait_until(&format!("{} is invited", n.name), || {
            ok(n, json!({"cmd": "group_list"}))["groups"]
                .as_array()
                .unwrap()
                .iter()
                .any(|x| x["group_id"] == gid.as_str() && x["status"] == "invited")
        });
        ok(n, json!({"cmd": "group_accept", "group": gid}));
    }
    for n in [a, b, c] {
        wait_until(&format!("{} sees three members", n.name), || {
            ok(n, json!({"cmd": "group_list"}))["groups"]
                .as_array()
                .unwrap()
                .iter()
                .any(|x| {
                    x["group_id"] == gid.as_str()
                        && x["members"].as_array().is_some_and(|m| m.len() == 3)
                })
        });
    }
    let q = sent_id(&ok(
        b,
        json!({"cmd": "group_send", "group": gid, "text": "who brings cake?"}),
    ));
    for n in [a, c] {
        wait_until(&format!("{} has bob's question", n.name), || {
            group_item(n, &gid, &q).is_some()
        });
    }
    // Carol answers with a quote: every member sees it
    let r = sent_id(&ok(
        c,
        json!({"cmd": "group_send", "group": gid, "text": "me", "reply_to": q}),
    ));
    for n in [a, b] {
        wait_until(&format!("{} sees carol's quote", n.name), || {
            group_item(n, &gid, &r)
                .is_some_and(|m| m["reply"]["id"] == q.as_str() && m["reply"]["found"] == true)
        });
    }
    assert_eq!(group_item(b, &gid, &r).unwrap()["reply"]["own"], true);
    // Bob edits his question
    ok(
        b,
        json!({"cmd": "message_edit", "group": gid, "id": q, "text": "who brings the cake?"}),
    );
    for n in [a, c] {
        wait_until(&format!("{} sees the edit", n.name), || {
            group_item(n, &gid, &q)
                .is_some_and(|m| m["text"] == "who brings the cake?" && m["edited_ms"].is_u64())
        });
    }
    // Carol cannot delete Bob's message
    let d = owner(
        c,
        json!({"cmd": "message_delete", "group": gid, "id": q, "everyone": true}),
    );
    assert_eq!(d["err"]["code"], "not_found", "{d}");
    // A forward from the group to a contact
    let f = ok(
        a,
        json!({"cmd": "forward", "group": gid, "id": q, "to_contact": "bob"}),
    );
    let fid = sent_id(&f);
    wait_until("bob gets the forward", || {
        item(b, "alice", &fid)
            .is_some_and(|m| m["forwarded"] == true && m["text"] == "who brings the cake?")
    });
    // Bob deletes his question for everyone
    ok(
        b,
        json!({"cmd": "message_delete", "group": gid, "id": q, "everyone": true}),
    );
    for n in [a, c] {
        wait_until(&format!("{} sees the deletion", n.name), || {
            group_item(n, &gid, &q).is_some_and(|m| m["deleted"] == true && m.get("text").is_none())
        });
    }
}

fn files(n: &Node) -> Vec<Value> {
    n.json(&["files", "pending", "--all"])["files"]
        .as_array()
        .unwrap()
        .clone()
}

fn wait_file(n: &Node, what: &str, f: impl Fn(&Value) -> bool) -> Value {
    let t = Instant::now();
    loop {
        let all = files(n);
        if let Some(x) = all.iter().find(|x| f(x)) {
            return x.clone();
        }
        assert!(
            t.elapsed() < Duration::from_secs(90),
            "{}: {what}: {all:?}",
            n.name
        );
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// A small PNG (a real image the check knows), written to `path`.
fn png(path: &std::path::Path) -> String {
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

/// The EICAR test string (not a virus: the standard antivirus test), assembled from parts.
fn eicar() -> Vec<u8> {
    let mut v = b"X5O!P%@AP[4\\PZX54(P^)7CC)7}$".to_vec();
    v.extend_from_slice(b"EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*");
    v
}

/// D-216: Bob sends Alice a photo she has not saved (level 3: it waits for her, checked clean). She forwards it at once
/// to Carol and into a group: both get the same bytes, marked forwarded, with the size Bob described, and nothing says
/// who sent it first. A file the check holds (the EICAR test string) is refused with `file_held`, one not here yet (Bob
/// kept Limited: nothing is downloaded before a tap) with `file_not_ready`, and neither goes anywhere. Negative control:
/// with the verdict test of `antenna_files::quarantine::clean_to_hand_on` removed, the EICAR forward goes and this test
/// fails at "held".
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn a_received_file_is_forwarded_unsaved_only_when_its_check_passed_it() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(
        root.path(),
        &relay,
        &[("alice", &[]), ("bob", &[]), ("carol", &[])],
    );
    let (a, b, c) = (&ns[0], &ns[1], &ns[2]);
    pair(a, b, 3);
    pair(a, c, 3);
    b.send("alice", "hi");
    a.send("carol", "hi");
    wait_until("the first messages", || {
        !a.inbox().is_empty() && !c.inbox().is_empty()
    });

    // A photo from Bob, checked and waiting for Alice: not saved
    let src = png(&root.path().join("IMG_0007.png"));
    let fid = b.json(&["share", "alice", &src])["id"]
        .as_str()
        .unwrap()
        .to_string();
    wait_until("bob describes the photo", || {
        ok(
            b,
            json!({"cmd": "file_media", "id": fid, "width": 1280, "height": 960}),
        )["sent"]
            == true
    });
    let got = wait_file(a, "the photo checked at alice", |x| {
        x["id"] == fid.as_str() && x["state"] == "checked" && x["media"]["width"] == 1280
    });
    assert_eq!(got["verdict"], "clean", "{got}");
    assert!(got["saved_path"].is_null(), "not saved: {got}");
    let mid = got["message_id"].as_str().unwrap().to_string();

    // Person to person: Carol gets the same bytes, marked forwarded, with the size Bob described
    let f = ok(
        a,
        json!({"cmd": "forward", "contact": "bob", "id": mid, "to_contact": "carol"}),
    );
    let sent = sent_id(&f);
    wait_until("carol gets the forwarded photo", || {
        item(c, "alice", &sent).is_some_and(|m| m["forwarded"] == true && m["kind"] == "file")
    });
    let at_c = wait_file(c, "the forwarded photo at carol", |x| {
        x["message_id"] == sent.as_str() && x["state"] == "checked"
    });
    assert_eq!(
        (&at_c["blake3"], &at_c["size"], &at_c["name"]),
        (&got["blake3"], &got["size"], &got["name"]),
        "the same bytes: {at_c}"
    );
    assert_ne!(at_c["id"], got["id"], "a new offer, encrypted anew");
    wait_until("the size goes with it", || {
        files(c)
            .iter()
            .any(|x| x["message_id"] == sent.as_str() && x["media"]["width"] == 1280)
    });
    assert!(
        !serde_json::to_string(&item(c, "alice", &sent).unwrap())
            .unwrap()
            .contains("bob"),
        "nothing names who sent it first"
    );

    // Into a group (Alice and Carol): the member gets it there
    let g = ok(a, json!({"cmd": "group_create", "name": "Trip"}));
    let gid = g["group_id"].as_str().unwrap().to_string();
    wait_until("alice invites carol", || {
        owner(
            a,
            json!({"cmd": "group_invite", "group": gid, "contact": "carol"}),
        )
        .get("ok")
        .is_some()
    });
    wait_until("carol is invited", || {
        ok(c, json!({"cmd": "group_list"}))["groups"]
            .as_array()
            .unwrap()
            .iter()
            .any(|x| x["group_id"] == gid.as_str() && x["status"] == "invited")
    });
    ok(c, json!({"cmd": "group_accept", "group": gid}));
    wait_until("two members at alice", || {
        ok(a, json!({"cmd": "group_list"}))["groups"]
            .as_array()
            .unwrap()
            .iter()
            .any(|x| {
                x["group_id"] == gid.as_str()
                    && x["members"].as_array().is_some_and(|m| m.len() == 2)
            })
    });
    let gf = sent_id(&ok(
        a,
        json!({"cmd": "forward", "contact": "bob", "id": mid, "to_group": gid}),
    ));
    wait_until("carol gets it in the group", || {
        group_item(c, &gid, &gf).is_some_and(|m| m["forwarded"] == true && m["kind"] == "file")
    });

    // Held by the check: refused, nothing goes
    let bad = root.path().join("notes.txt");
    std::fs::write(&bad, eicar()).unwrap();
    let hid = b.json(&["share", "alice", bad.to_str().unwrap()])["id"]
        .as_str()
        .unwrap()
        .to_string();
    let held = wait_file(a, "the EICAR file checked at alice", |x| {
        x["id"] == hid.as_str() && x["state"] == "checked"
    });
    let before = history(c, "alice").len();
    let r = owner(
        a,
        json!({"cmd": "forward", "contact": "bob", "id": held["message_id"], "to_contact": "carol"}),
    );
    assert_eq!(r["err"]["code"], "file_held", "held: {r}");

    // Not here yet: Alice keeps Bob Limited, so his next file waits for her tap undownloaded
    a.json(&["close", "bob", "limited"]);
    let later = png(&root.path().join("IMG_0008.png"));
    let lid = b.json(&["share", "alice", &later])["id"]
        .as_str()
        .unwrap()
        .to_string();
    let offered = wait_file(a, "the offer at alice", |x| x["id"] == lid.as_str());
    assert_eq!(offered["state"], "offered", "{offered}");
    let r = owner(
        a,
        json!({"cmd": "forward", "contact": "bob", "id": offered["message_id"], "to_contact": "carol"}),
    );
    assert_eq!(r["err"]["code"], "file_not_ready", "{r}");
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(history(c, "alice").len(), before, "nothing went to carol");
}
