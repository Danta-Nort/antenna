// SPDX-License-Identifier: AGPL-3.0-only
//! Files, photos and videos in a group (PROTOCOL §28.5, D-172; experimental): three real daemons on loopback. Alice
//! (the sequencer) has links with Bob and Carol. Alice sends a 50 MB file, a camera's HEIC photo and its HEVC HDR
//! video: each is encrypted once, and Bob and Carol save byte-identical copies (SHA-256). Bob and Carol are contacts
//! too: they recognise each other in the group (PROTOCOL §28.12), and Bob's photo reaches Carol over their own link, at
//! its level. Once Alice removes Carol, a new file never reaches her, and Alice stops serving the group's files over
//! the link with her. A file with a secret is refused. When Bob is not Carol's contact, his photo reaches Alice, and
//! Carol receives it at the stranger's level, never as Alice's (D-224). Real `antennad` and `antenna`; the fixtures are
//! `crates/antenna-files/tests/corpus/media` (D-159).

// The file check needs the worker sandbox (D-P-12); on other OSes it fails closed and files never reach "checked".
#![cfg(any(target_os = "linux", target_os = "macos"))]

mod common;

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use common::*;
use serde_json::Value;
use sha2::{Digest, Sha256};

const T: Duration = Duration::from_secs(120);

fn nodes(root: &Path, names: &[&str]) -> Vec<Node> {
    names
        .iter()
        .map(|n| {
            let mut x = Node::new(root, n, Net::Local);
            x.start();
            x.init();
            x
        })
        .collect()
}

fn wait_until(what: &str, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < T, "timeout waiting for {what}");
        std::thread::sleep(Duration::from_millis(250));
    }
}

fn group(n: &Node, gid: &str) -> Option<Value> {
    n.json(&["group", "list"])["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|g| g["group_id"] == gid)
        .cloned()
}

fn status(n: &Node, gid: &str) -> String {
    group(n, gid)
        .map(|g| g["status"].as_str().unwrap().to_string())
        .unwrap_or_default()
}

fn members(n: &Node, gid: &str) -> usize {
    group(n, gid).map_or(0, |g| g["members"].as_array().unwrap().len())
}

fn messages(n: &Node, gid: &str) -> Vec<Value> {
    n.json(&["group", "messages", gid, "--limit", "100"])["messages"]
        .as_array()
        .unwrap()
        .clone()
}

fn files(n: &Node) -> Vec<Value> {
    n.json(&["files", "pending", "--all"])["files"]
        .as_array()
        .unwrap()
        .clone()
}

fn sha256(data: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(&Sha256::digest(data))
}

fn corpus(file: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../antenna-files/tests/corpus/media")
        .join(file)
}

/// A group of three: Alice creates it and invites Bob and Carol, who accept.
fn family(alice: &Node, bob: &Node, carol: &Node) -> String {
    let g = alice.json(&["group", "create", "Family"]);
    let gid = g["group_id"].as_str().unwrap().to_string();
    for c in ["bob", "carol"] {
        wait_until(&format!("alice invites {c}"), || {
            alice
                .x(&["--json", "group", "invite", &gid, c])
                .status
                .success()
        });
    }
    for n in [bob, carol] {
        wait_until(&format!("{} sees the invitation", n.name), || {
            status(n, &gid) == "invited"
        });
        n.json(&["group", "accept", &gid]);
    }
    for n in [alice, bob, carol] {
        wait_until(&format!("{} has three members", n.name), || {
            status(n, &gid) == "member" && members(n, &gid) == 3
        });
    }
    gid
}

/// `n` knows the member who is `contact`'s node as that contact in the group (PROTOCOL §28.12).
fn knows(n: &Node, gid: &str, contact: &str) -> bool {
    group(n, gid).is_some_and(|g| {
        g["members"]
            .as_array()
            .is_some_and(|ms| ms.iter().any(|m| m["contact"] == contact))
    })
}

/// Sends `path` to the group from `n`: the new file's ID.
fn send_file(n: &Node, gid: &str, path: &Path) -> String {
    let s = n.json(&["group", "send-file", gid, path.to_str().unwrap()]);
    assert_eq!(s["type"], "group_sent", "{s}");
    s["file_id"].as_str().unwrap().to_string()
}

/// The member `n` gets file `id` into its quarantine, checked; the owner accepts it; the saved file is returned.
fn receive(n: &Node, id: &str) -> (Value, Vec<u8>) {
    let t = Instant::now();
    let f = loop {
        let last = files(n);
        if let Some(f) = last
            .iter()
            .find(|x| x["id"] == id && matches!(x["state"].as_str(), Some("checked" | "accepted")))
        {
            break f.clone();
        }
        assert!(
            t.elapsed() < T,
            "{}: file {id} never checked: {last:?}",
            n.name
        );
        std::thread::sleep(Duration::from_millis(250));
    };
    let f = if f["state"] == "checked" {
        let v = n.json(&["files", "accept", id]);
        assert_eq!(v["state"], "accepted", "{}: {v}", n.name);
        v
    } else {
        f
    };
    let saved = PathBuf::from(f["saved_path"].as_str().unwrap_or_else(|| panic!("{f}")));
    (f.clone(), std::fs::read(&saved).unwrap())
}

/// Alice's records of what she serves over the link with `contact`: `<data>/quarantine/<link>/out/<file id>`.
fn serving(alice: &Node, contact: &str) -> Vec<String> {
    let link = alice.contact(contact)["link_id"]
        .as_str()
        .unwrap()
        .to_string();
    let dir = alice.dir.join("quarantine").join(link).join("out");
    std::fs::read_dir(dir)
        .map(|rd| {
            rd.flatten()
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .collect()
        })
        .unwrap_or_default()
}

#[test]
fn group_files_are_encrypted_once_and_arrive_bit_identical_and_a_removed_member_gets_no_new_one() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob", "carol"]);
    let (alice, bob, carol) = (&ns[0], &ns[1], &ns[2]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);
    pair(bob, carol, 3);
    let gid = family(alice, bob, carol);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();

    // A 50 MB file and a camera's photo and video, from Alice to both
    let big: Vec<u8> = (0..50u32 * 1024 * 1024)
        .map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8)
        .collect();
    let mut sent = vec![("archive.bin".to_string(), big)];
    for (fixture, name) in [
        ("photo.heic", "IMG_0001.HEIC"),
        ("video-hdr.mov", "IMG_0002.MOV"),
    ] {
        sent.push((name.into(), std::fs::read(corpus(fixture)).unwrap()));
    }
    let mut ids = Vec::new();
    for (name, data) in &sent {
        let p = src.join(name);
        std::fs::write(&p, data).unwrap();
        ids.push(send_file(alice, &gid, &p));
    }
    // One ciphertext: every link of Alice serves the same blob for a file
    for id in &ids {
        for c in ["bob", "carol"] {
            assert!(serving(alice, c).contains(id), "alice serves {id} to {c}");
        }
    }
    // Group messages reach no agent (PROTOCOL §28.6): an agent of Bob's at level 3 neither sees nor accepts the file
    let tok = bob.agent_add("album", &["--local-level", "0"]);
    // A person's photo is checked and, from a contact kept Normal at level 2+, saved by itself (D-165 as built)
    wait_until("bob has the photo checked", || {
        files(bob).iter().any(|x| {
            x["id"] == ids[1].as_str()
                && matches!(x["state"].as_str(), Some("checked" | "accepted"))
        })
    });
    let (code, v) = bob.agent(&tok, &["files", "accept", &ids[1]]);
    assert_ne!(code, 0, "an agent accepted a group file: {v}");
    let (_, v) = bob.agent(&tok, &["files", "pending"]);
    assert!(
        !v.to_string().contains(ids[1].as_str()),
        "an agent sees a group file: {v}"
    );
    for n in [bob, carol] {
        let on = messages(n, &gid);
        for ((name, data), id) in sent.iter().zip(&ids) {
            let (f, got) = receive(n, id);
            assert_eq!(f["name"], name.as_str(), "{f}");
            let (want, have) = (sha256(data), sha256(&got));
            println!(
                "{}: sent {want} received {have} {name} {} bytes",
                n.name,
                got.len()
            );
            assert_eq!(have, want, "{}: {name} bit-identical", n.name);
            let m = on
                .iter()
                .chain(messages(n, &gid).iter())
                .find(|m| m["file"]["id"] == id.as_str())
                .cloned()
                .unwrap_or_else(|| panic!("{}: no group message for {id}", n.name));
            assert_eq!(m["file"]["original"], true, "{m}");
            assert_eq!(m["contact"], "alice", "{m}");
        }
        let heic = files(n)
            .into_iter()
            .find(|x| x["id"] == ids[1].as_str())
            .unwrap();
        assert_eq!(heic["mime"], "image/heic", "{heic}");
        assert_eq!(heic["verdict"], "clean", "{heic}");
        let mov = files(n)
            .into_iter()
            .find(|x| x["id"] == ids[2].as_str())
            .unwrap();
        assert_eq!(mov["mime"], "video/quicktime", "{mov}");
    }

    // Each member's accept receipt (its refs name the group message) ends the serving over its link
    wait_until("alice stops serving what bob accepted", || {
        let s = serving(alice, "bob");
        ids.iter().all(|id| !s.contains(id))
    });

    // Bob's photo reaches Carol, his contact, over their own link once they recognise each other (D-224)
    wait_until("bob and carol recognise each other", || {
        knows(carol, &gid, "bob") && knows(bob, &gid, "carol")
    });
    let p = src.join("IMG_0003.HEIC");
    let photo = std::fs::read(corpus("photo.heic")).unwrap();
    std::fs::write(&p, &photo).unwrap();
    let id = send_file(bob, &gid, &p);
    let (f, got) = receive(carol, &id);
    assert_eq!(sha256(&got), sha256(&photo), "bit-identical");
    assert_eq!(
        f["link_id"],
        carol.contact("bob")["link_id"],
        "under the link with bob: {f}"
    );
    assert_eq!(f["contact"], "bob", "{f}");

    // A file with a secret needs an approval, which groups do not have yet: refused, nothing sent
    let p = src.join("notes.txt");
    std::fs::write(&p, "deploy key: AKIAIOSFODNN7EXAMPLE\n").unwrap();
    let out = alice.x(&["--json", "group", "send-file", &gid, p.to_str().unwrap()]);
    assert!(!out.status.success(), "a file with a secret is refused");
    assert!(
        String::from_utf8_lossy(&out.stdout).contains("denied"),
        "{}",
        String::from_utf8_lossy(&out.stdout)
    );

    // A file Carol has not answered yet is still served to her...
    let p = src.join("pending.bin");
    std::fs::write(&p, vec![7u8; 64 * 1024]).unwrap();
    let pending = send_file(alice, &gid, &p);
    assert!(serving(alice, "carol").contains(&pending));
    wait_until("carol has the pending file", || {
        files(carol).iter().any(|x| x["id"] == pending.as_str())
    });
    // ...until Alice removes Carol: the link with her serves none of the group's files any more
    alice.json(&["group", "remove", &gid, "carol"]);
    wait_until("carol is out", || status(carol, &gid) == "left");
    wait_until("bob sees two members", || members(bob, &gid) == 2);
    wait_until("alice stops serving the group's files to carol", || {
        serving(alice, "carol").is_empty()
    });
    let carol_before = messages(carol, &gid).len();
    let p = src.join("after.bin");
    let after: Vec<u8> = (0..1024 * 1024u32).map(|i| (i % 251) as u8).collect();
    std::fs::write(&p, &after).unwrap();
    let id = send_file(alice, &gid, &p);
    assert!(!serving(alice, "carol").contains(&id));
    let (_, got) = receive(bob, &id);
    assert_eq!(sha256(&got), sha256(&after));
    // Carol's node is reachable all along: the group gives it nothing, and nothing is served to it
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(
        messages(carol, &gid).len(),
        carol_before,
        "no new message for carol"
    );
    assert!(
        !files(carol).iter().any(|x| x["id"] == id.as_str()),
        "carol has no record of the file"
    );
    assert!(serving(alice, "carol").is_empty());
}

/// GROUPS.md §3.1, D-224: Bob is not Carol's contact, so for Carol he is a stranger at level 1, which takes no files
/// (SPEC §9), even though his photo comes to her through Alice, her contact at level 3. Carol's node keeps no record of
/// it: nothing under her link with Alice, nothing in Alice's folder, nothing labelled as Alice; the group message is
/// Bob's. Alice, Bob's contact, receives it under the link with him. Alice's own photo reaches Carol at Alice's level.
#[test]
fn a_strangers_group_file_is_not_received_as_the_sequencers() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob", "carol"]);
    let (alice, bob, carol) = (&ns[0], &ns[1], &ns[2]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);
    let gid = family(alice, bob, carol);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    let photo = std::fs::read(corpus("photo.heic")).unwrap();
    let carols_alice = carol.contact("alice")["link_id"].clone();

    // The control: the sequencer's own photo reaches Carol at Alice's level, under the link with her
    let p = src.join("IMG_0010.HEIC");
    std::fs::write(&p, &photo).unwrap();
    let id = send_file(alice, &gid, &p);
    let (f, got) = receive(carol, &id);
    assert_eq!(sha256(&got), sha256(&photo));
    assert_eq!(f["link_id"], carols_alice, "{f}");
    assert_eq!(f["contact"], "alice", "{f}");
    assert_eq!(
        f["dest"], "shared",
        "level 3 saves into the shared folder: {f}"
    );

    // Bob's photo: Alice, his contact, receives it under the link with him
    let p = src.join("IMG_0011.HEIC");
    std::fs::write(&p, &photo).unwrap();
    let id = send_file(bob, &gid, &p);
    let (f, got) = receive(alice, &id);
    assert_eq!(sha256(&got), sha256(&photo));
    assert_eq!(f["link_id"], alice.contact("bob")["link_id"], "{f}");
    assert_eq!(f["contact"], "bob", "{f}");

    // Carol has the message, as Bob's, and no file record: a stranger's level takes no files
    let bob_member = messages(alice, &gid)
        .into_iter()
        .find(|m| m["file"]["id"] == id.as_str())
        .unwrap()["author"]
        .clone();
    let mut on_carol = Value::Null;
    wait_until("carol has bob's message", || {
        on_carol = messages(carol, &gid)
            .into_iter()
            .find(|m| m["file"]["id"] == id.as_str())
            .unwrap_or(Value::Null);
        !on_carol.is_null()
    });
    // Alice fetched it and serves it over her link with Carol; Carol's node had all the time it needs to take it
    wait_until("alice serves bob's photo to carol", || {
        serving(alice, "carol").contains(&id)
    });
    std::thread::sleep(Duration::from_secs(3));
    let got = files(carol);
    assert!(
        !got.iter().any(|x| x["id"] == id.as_str()),
        "a stranger's file was received as Alice's: {:?}",
        got.iter().find(|x| x["id"] == id.as_str())
    );
    let names = walk(&carol.links());
    assert!(
        !names.iter().any(|n| n.ends_with("IMG_0011.HEIC")),
        "a stranger's photo is in a contact's folder: {names:?}"
    );
    assert_eq!(on_carol["author"], bob_member, "{on_carol}");
    assert!(
        on_carol["contact"].is_null(),
        "not labelled as anyone's contact: {on_carol}"
    );
    assert!(
        on_carol["file"]["link_id"].is_null(),
        "no record under any link: {on_carol}"
    );
}

/// Every file path under `dir`.
fn walk(dir: &Path) -> Vec<String> {
    let mut out = Vec::new();
    let Ok(rd) = std::fs::read_dir(dir) else {
        return out;
    };
    for e in rd.flatten() {
        let p = e.path();
        if p.is_dir() {
            out.extend(walk(&p));
        } else {
            out.push(p.to_string_lossy().into_owned());
        }
    }
    out
}

/// D-224, PROTOCOL §28.12: Bob and Carol are contacts at level 2, both members through Alice (level 3 with each). Once
/// they recognise each other in the group, Bob's photo reaches Carol over their own link, at their level (2: into
/// quarantine and her inbox, never Alice's shared folder), under Bob's name, and the group message is Bob's. Alice's
/// own photo still comes at Alice's level.
#[test]
fn a_contacts_group_file_arrives_under_their_own_link_at_their_level() {
    // Levels 1–2 go only through a relay (D-26): a local one
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns: Vec<Node> = ["alice", "bob", "carol"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::LocalRelay(relay.url.clone()));
            x.start();
            x.init();
            x
        })
        .collect();
    let (alice, bob, carol) = (&ns[0], &ns[1], &ns[2]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);
    pair(bob, carol, 2);
    let gid = family(alice, bob, carol);
    let src = root.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    let photo = std::fs::read(corpus("photo.heic")).unwrap();
    wait_until("bob and carol recognise each other", || {
        knows(carol, &gid, "bob") && knows(bob, &gid, "carol")
    });

    let p = src.join("IMG_0020.HEIC");
    std::fs::write(&p, &photo).unwrap();
    let id = send_file(bob, &gid, &p);
    let (f, got) = receive(carol, &id);
    assert_eq!(sha256(&got), sha256(&photo));
    assert_eq!(f["link_id"], carol.contact("bob")["link_id"], "{f}");
    assert_eq!(f["contact"], "bob", "{f}");
    assert_eq!(f["dest"], "inbox", "level 2 saves into the inbox: {f}");
    let m = messages(carol, &gid)
        .into_iter()
        .find(|m| m["file"]["id"] == id.as_str())
        .unwrap();
    assert_eq!(m["contact"], "bob", "{m}");
    assert_eq!(m["file"]["link_id"], carol.contact("bob")["link_id"], "{m}");

    // The control: the sequencer's own photo at the sequencer's level
    let p = src.join("IMG_0021.HEIC");
    std::fs::write(&p, &photo).unwrap();
    let id = send_file(alice, &gid, &p);
    let (f, _) = receive(carol, &id);
    assert_eq!(f["contact"], "alice", "{f}");
    assert_eq!(f["dest"], "shared", "{f}");
}
