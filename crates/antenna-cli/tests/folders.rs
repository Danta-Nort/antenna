// SPDX-License-Identifier: AGPL-3.0-only
//! Chat folders with real daemons (CONTROL §51, D-230): kept in the node's encrypted store and listed after a restart;
//! three built-in folders that move and hide but are never renamed or deleted; at most 20 folders of the owner's own,
//! names of at most 24 characters; a chat in several folders; deleting a folder keeps its chats; "Show first" goes with
//! its folder; the owner's word on a chat; a chat that no longer exists leaves every folder. And the service node's
//! word (`service/1`): a contact of a `--service-address` node sees `peer_service`, and nothing else changes for it.
//! An agent has none of the commands (`agents.rs` holds them with the other owner-only ones).
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test folders`.

#![cfg(unix)]

mod common;

use std::{
    io::{BufRead, BufReader, Write},
    os::unix::net::UnixStream,
    time::{Duration, Instant},
};

use common::*;
use serde_json::{Value, json};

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
    assert_eq!(r["ok"]["type"], "folders", "{r}");
    r["ok"].clone()
}

fn err(n: &Node, req: Value) -> String {
    let r = owner(n, req.clone());
    r["err"]["code"]
        .as_str()
        .unwrap_or_else(|| panic!("{req} should fail: {r}"))
        .to_string()
}

fn ids(f: &Value) -> Vec<String> {
    f["folders"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x["id"].as_str().unwrap().to_string())
        .collect()
}

fn folder<'a>(f: &'a Value, id: &str) -> &'a Value {
    f["folders"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["id"] == id)
        .unwrap_or_else(|| panic!("no folder {id} in {f}"))
}

fn node(root: &std::path::Path, name: &str) -> Node {
    let mut n = Node::new(root, name, Net::Local);
    n.start();
    n.init();
    n
}

/// Everything the owner sets is kept across a restart; the limits hold; deleting a folder keeps its chats.
#[test]
fn folders_are_kept_bounded_and_deleting_one_keeps_its_chats() {
    let root = tempfile::tempdir().unwrap();
    let mut a = node(root.path(), "alice");
    let b = node(root.path(), "bob");
    let link = pair(&a, &b, 3).link_id;
    let bob = format!("link:{link}");

    // A node with no folder of its own has the three built-in ones
    let f = ok(&a, json!({"cmd": "folders"}));
    assert_eq!(ids(&f), ["all", "people", "agents"], "{f}");
    assert_eq!(folder(&f, "all")["builtin"], true);
    assert!(f.get("main").is_none(), "{f}");

    // Two folders of the owner's own, one chat in both; a name is trimmed; a chat that does not exist is left out
    let gone = format!("link:{}", "0".repeat(64));
    let f = ok(
        &a,
        json!({"cmd": "folder_set", "name": "  Family ", "icon": "family", "chats": [bob, gone]}),
    );
    assert_eq!(ids(&f), ["all", "people", "agents", "f1"]);
    let fam = folder(&f, "f1");
    assert_eq!(fam["name"], "Family");
    assert_eq!(fam["icon"], "family");
    assert_eq!(
        fam["chats"],
        json!([bob]),
        "a removed chat is not listed: {fam}"
    );
    let f = ok(
        &a,
        json!({"cmd": "folder_set", "name": "Work", "chats": [bob]}),
    );
    assert_eq!(
        folder(&f, "f2")["chats"],
        json!([bob]),
        "a chat in two folders"
    );

    // The order, "Show first", a hidden built-in folder, the owner's word on bob
    let f = ok(&a, json!({"cmd": "folder_order", "ids": ["f2", "agents"]}));
    assert_eq!(ids(&f), ["f2", "agents", "all", "people", "f1"]);
    ok(&a, json!({"cmd": "folders_main", "id": "f1"}));
    ok(
        &a,
        json!({"cmd": "folder_set", "id": "people", "hidden": true}),
    );
    let f = ok(
        &a,
        json!({"cmd": "folders_kind", "chat": bob, "kind": "agent"}),
    );
    assert_eq!(f["kinds"], json!([{"chat": bob, "kind": "agent"}]), "{f}");

    // A restart keeps all of it
    a.stop();
    a.start();
    a.unlock();
    let f = ok(&a, json!({"cmd": "folders"}));
    assert_eq!(ids(&f), ["f2", "agents", "all", "people", "f1"], "{f}");
    assert_eq!(f["main"], "f1");
    assert_eq!(folder(&f, "people")["hidden"], true);
    assert_eq!(folder(&f, "f1")["chats"], json!([bob]));
    assert_eq!(f["kinds"][0]["kind"], "agent");

    // Names: 1–24 characters; a new folder needs one; a built-in folder keeps its name and chats; All is never main
    assert_eq!(
        err(&a, json!({"cmd": "folder_set", "name": "x".repeat(25)})),
        "bad_request"
    );
    let f = ok(&a, json!({"cmd": "folder_set", "name": "é".repeat(24)}));
    assert_eq!(folder(&f, "f3")["name"], "é".repeat(24));
    assert_eq!(
        err(&a, json!({"cmd": "folder_set", "name": "   "})),
        "bad_request"
    );
    assert_eq!(
        err(&a, json!({"cmd": "folder_set", "icon": "star"})),
        "bad_request"
    );
    assert_eq!(
        err(
            &a,
            json!({"cmd": "folder_set", "id": "agents", "name": "Bots"})
        ),
        "bad_request"
    );
    assert_eq!(
        err(&a, json!({"cmd": "folder_set", "id": "f9", "name": "Nope"})),
        "not_found"
    );
    assert_eq!(
        err(
            &a,
            json!({"cmd": "folder_set", "name": "Bad", "chats": ["bob"]})
        ),
        "bad_request"
    );
    assert_eq!(
        err(&a, json!({"cmd": "folders_main", "id": "all"})),
        "bad_request"
    );
    assert_eq!(
        err(&a, json!({"cmd": "folder_order", "ids": ["f1", "f1"]})),
        "bad_request"
    );
    assert_eq!(
        err(
            &a,
            json!({"cmd": "folders_kind", "chat": bob, "kind": "robot"})
        ),
        "bad_request"
    );
    assert_eq!(
        err(
            &a,
            json!({"cmd": "folders_kind", "chat": gone, "kind": "agent"})
        ),
        "not_found"
    );

    // At most 20 folders of the owner's own (the built-in ones are not counted)
    for i in 4..=20 {
        ok(
            &a,
            json!({"cmd": "folder_set", "name": format!("Folder {i}")}),
        );
    }
    assert_eq!(
        err(&a, json!({"cmd": "folder_set", "name": "One more"})),
        "forbidden"
    );

    // Built-in folders are hidden, never deleted; deleting the owner's folder keeps the chat (in Work, in the list)
    // and takes "Show first" with it
    assert_eq!(
        err(&a, json!({"cmd": "folder_delete", "id": "all"})),
        "bad_request"
    );
    let f = ok(&a, json!({"cmd": "folder_delete", "id": "f1"}));
    assert!(!ids(&f).contains(&"f1".to_string()), "{f}");
    assert!(
        f.get("main").is_none(),
        "Show first went with its folder: {f}"
    );
    assert_eq!(folder(&f, "f2")["chats"], json!([bob]));
    assert!(a.contacts().iter().any(|c| c["link_id"] == link.as_str()));
    assert_eq!(
        err(&a, json!({"cmd": "folder_delete", "id": "f1"})),
        "not_found"
    );
    // A deleted folder's ID is never given again
    let f = ok(&a, json!({"cmd": "folder_set", "name": "Again"}));
    assert!(ids(&f).contains(&"f21".to_string()), "{f}");

    // The contact removed: it leaves every folder and the owner's words by itself
    a.owner_json(&["revoke", "bob"]);
    let f = ok(&a, json!({"cmd": "folders"}));
    assert!(folder(&f, "f2").get("chats").is_none(), "{f}");
    assert!(f.get("kinds").is_none(), "{f}");
}

/// The `folders_changed` event reaches the owner's other windows; an agent's subscription never hears of folders.
#[test]
fn another_window_hears_a_folder_change_and_an_agent_never_does() {
    const T: Duration = Duration::from_secs(20);
    let root = tempfile::tempdir().unwrap();
    let a = node(root.path(), "alice");
    let token = a.agent_add("watcher", &["--local-level", "0"]);
    let mut owner_sub = Proc::spawn({
        let mut c = a.cmd();
        c.args(["--json", "events"]);
        c
    });
    owner_sub.event("subscribed", T);
    let mut agent_sub = Proc::spawn({
        let mut c = a.agent_cmd(&token);
        c.args(["--json", "events"]);
        c
    });
    agent_sub.event("subscribed", T);
    ok(&a, json!({"cmd": "folder_set", "name": "Family"}));
    let e = owner_sub.event("folders_changed", T);
    assert_eq!(e["folders"][3]["name"], "Family", "{e}");
    // The agent's subscription, stopped after the owner's heard the change: nothing about folders in it
    ok(&a, json!({"cmd": "folder_set", "id": "f1", "name": "Home"}));
    owner_sub.wait_for("the rename", T, |e| {
        e["kind"] == "folders_changed" && e["folders"][3]["name"] == "Home"
    });
    std::thread::sleep(Duration::from_secs(1));
    let _ = agent_sub.child.kill();
    let (_, seen) = agent_sub.finish_all(T);
    assert!(
        seen.iter().all(|e| e["kind"] != "folders_changed"),
        "an agent never learns the owner's folders: {seen:?}"
    );
}

/// A service node says so (`service/1`, D-230): its contact's `contacts` shows `peer_service`, for sorting only (the
/// level stays as added); an ordinary node says nothing of the kind.
#[test]
fn a_service_node_says_it_is_one_and_nothing_else_changes() {
    let relay = LocalRelay::start();
    let net = Net::LocalRelay(relay.url.clone());
    let root = tempfile::tempdir().unwrap();
    let mut s = Node::new(root.path(), "support", net.clone());
    s.extra_args = vec!["--service-address".into(), "3".into()];
    s.start();
    s.init();
    let file = s.dir.join("service-address.link");
    let t = Instant::now();
    let link = loop {
        if let Some(l) = std::fs::read_to_string(&file)
            .ok()
            .filter(|l| !l.trim().is_empty())
        {
            break l.trim().to_string();
        }
        assert!(
            t.elapsed() < Duration::from_secs(30),
            "no service address link"
        );
        std::thread::sleep(Duration::from_millis(150));
    };
    let mut a = Node::new(root.path(), "alice", net.clone());
    a.extra_args = vec!["--support-link".into(), link];
    a.start();
    a.init();
    let out = a.x_stdin(&["--json", "add", "antenna_support", "--name", "Alice"], "");
    assert!(out.status.success(), "{out:?}");
    let t = Instant::now();
    let c = loop {
        let c = a.contact("Antenna Support");
        if c["state"] == "active" && c["peer_service"] == true {
            break c;
        }
        assert!(
            t.elapsed() < Duration::from_secs(60),
            "the service node's word never came: {c}"
        );
        std::thread::sleep(Duration::from_millis(200));
    };
    assert_eq!(c["trust"], 2, "the word changes no level: {c}");
    // The service node's contact for Alice: an ordinary node, no such word
    let at_s = s
        .contacts()
        .into_iter()
        .find(|c| c["label"].as_str().unwrap_or("").starts_with("Alice"))
        .unwrap();
    assert!(at_s.get("peer_service").is_none(), "{at_s}");
}
