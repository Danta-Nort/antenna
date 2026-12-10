// SPDX-License-Identifier: AGPL-3.0-only
//! Group conversations over live links (PROTOCOL §28, `groups/0`; experimental): three real daemons on loopback. Alice
//! creates a group and invites Bob and Carol, her two contacts; Bob and Carol have no link with each other, so their
//! frames go through Alice, the sequencer (D-156). Messages flow every way; Alice removes Carol; Carol's node learns it
//! is out and gets nothing written afterwards. Real `antennad` and `antenna`.

// Live daemons over the control socket: on Windows the daemon does not start before W1 (D-134).
#![cfg(unix)]

mod common;

use std::time::{Duration, Instant};

use common::*;
use serde_json::Value;

const T: Duration = Duration::from_secs(60);

fn nodes(root: &std::path::Path, names: &[&str]) -> Vec<Node> {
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
        std::thread::sleep(Duration::from_millis(200));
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

fn texts(n: &Node, gid: &str) -> Vec<String> {
    n.json(&["group", "messages", gid, "--limit", "100"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|m| m["text"].as_str().map(str::to_string))
        .collect()
}

/// One of `n`'s own messages in the group, by its text: its ID and its delivery count (`delivered_to`, `recipients`).
fn own_message(n: &Node, gid: &str, text: &str) -> (String, Value) {
    let m = n.json(&["group", "messages", gid, "--limit", "100"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["text"] == text && m["own"] == true)
        .cloned()
        .unwrap_or_else(|| panic!("{} has no own message {text:?}", n.name));
    (m["id"].as_str().unwrap().to_string(), m["delivery"].clone())
}

/// `antenna group status`: each member's state by contact (`?` for a member with no link here).
fn marks(n: &Node, gid: &str, id: &str) -> (Value, Vec<(String, String)>) {
    let s = n.json(&["group", "status", gid, &id[..12]]);
    let each = s["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| {
            (
                m["contact"].as_str().unwrap_or("?").to_string(),
                m["state"].as_str().unwrap().to_string(),
            )
        })
        .collect();
    (s, each)
}

/// The system lines as `change:who` (`you`, the contact, or `?` for a member with no link here).
fn lines(n: &Node, gid: &str) -> Vec<String> {
    n.json(&["group", "messages", gid, "--limit", "100"])["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["kind"] == "event")
        .map(|m| {
            let e = &m["event"];
            let who = if e["you"] == true {
                "you"
            } else {
                e["contact"].as_str().unwrap_or("?")
            };
            format!("{}:{who}", e["change"].as_str().unwrap_or(""))
        })
        .collect()
}

#[test]
fn three_nodes_talk_in_a_group_and_a_removed_member_gets_nothing_after() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob", "carol"]);
    let (alice, bob, carol) = (&ns[0], &ns[1], &ns[2]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);

    let g = alice.json(&["group", "create", "Family"]);
    assert_eq!(g["type"], "group", "{g}");
    assert_eq!(g["status"], "member");
    assert_eq!(g["sequencer"], true);
    let gid = g["group_id"].as_str().unwrap().to_string();

    // The invitation needs the contact's features (`groups/0`), known once its node has said them
    for c in ["bob", "carol"] {
        wait_until(&format!("alice invites {c}"), || {
            let out = alice.x(&["--json", "group", "invite", &gid, c]);
            if !out.status.success() {
                eprintln!("invite {c}: {}", String::from_utf8_lossy(&out.stdout));
            }
            out.status.success()
        });
    }
    for n in [bob, carol] {
        wait_until(&format!("{} sees the invitation", n.name), || {
            status(n, &gid) == "invited"
        });
        let inv = group(n, &gid).unwrap();
        assert_eq!(inv["name"], "Family");
        assert_eq!(inv["invited_by"], "alice");
        let a = n.json(&["group", "accept", &gid[..12]]);
        assert_eq!(a["status"], "joining", "{a}");
    }
    for n in [alice, bob, carol] {
        wait_until(&format!("{} has three members", n.name), || {
            status(n, &gid) == "member" && members(n, &gid) == 3
        });
    }

    // Every way: Bob and Carol share no link, so Alice passes their frames on
    for (n, text) in [
        (alice, "from alice"),
        (bob, "from bob"),
        (carol, "from carol"),
    ] {
        let s = n.json(&["group", "send", &gid, text]);
        assert_eq!(s["type"], "group_sent", "{s}");
    }
    for n in [alice, bob, carol] {
        wait_until(&format!("{} has all three", n.name), || {
            let t = texts(n, &gid);
            ["from alice", "from bob", "from carol"]
                .iter()
                .all(|x| t.iter().any(|y| y == x))
        });
    }
    // Delivery marks (D-191): Alice's message went to each member over that member's link, and each node answered
    let (a_id, _) = own_message(alice, &gid, "from alice");
    wait_until("alice's message is with both", || {
        let (s, _) = marks(alice, &gid, &a_id);
        s["delivered_to"] == 2 && s["recipients"] == 2
    });
    let (_, count) = own_message(alice, &gid, "from alice");
    assert_eq!(
        count["delivered_to"], 2,
        "the count rides on the message: {count}"
    );
    // Bob's went to Alice, who passes it on to Carol: Alice's answer is hers, not Carol's
    let (b_id, _) = own_message(bob, &gid, "from bob");
    wait_until("bob's message is with alice", || {
        marks(bob, &gid, &b_id)
            .1
            .contains(&("alice".into(), "delivered".into()))
    });
    let (_, each) = marks(bob, &gid, &b_id);
    assert!(
        each.iter()
            .any(|(c, s)| c == "?" && (s == "with_admin" || s == "delivered")),
        "{each:?}"
    );
    // A message is named by its ID, or the latest one of yours by default
    let latest = bob.json(&["group", "status", &gid]);
    assert_eq!(latest["id"], b_id.as_str());
    let human = bob.x(&["group", "status", &gid]);
    assert!(
        String::from_utf8_lossy(&human.stdout).contains("alice (admin): delivered"),
        "{human:?}"
    );

    let on_bob = bob.json(&["group", "messages", &gid]);
    let from_alice = on_bob["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["text"] == "from alice")
        .unwrap();
    assert_eq!(from_alice["contact"], "alice", "{from_alice}");
    assert_eq!(from_alice["own"], false);
    let alice_link = from_alice["link_id"].as_str().expect("the author's link");
    let me_on_bob = group(bob, &gid).unwrap()["members"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["contact"] == "alice")
        .map(|m| m["link_id"].clone());
    assert_eq!(
        me_on_bob,
        Some(Value::from(alice_link)),
        "members carry their link"
    );

    // Each node wrote its own system lines from the commits it applied
    // (Bob and Carol accept at nearly the same time: who was added first varies)
    let mut on_alice = lines(alice, &gid);
    on_alice[1..].sort();
    assert_eq!(on_alice, ["created:you", "added:bob", "added:carol"]);
    let on_bob = lines(bob, &gid);
    assert_eq!(
        on_bob.first().map(String::as_str),
        Some("joined:you"),
        "{on_bob:?}"
    );
    assert!(
        on_bob[1..].iter().all(|l| l == "added:?"),
        "Carol has no link with Bob: {on_bob:?}"
    );

    // Alice removes Carol: Carol's node learns it is out, Bob sees two members
    let r = alice.json(&["group", "remove", &gid, "carol"]);
    assert_eq!(r["members"].as_array().unwrap().len(), 2, "{r}");
    wait_until("carol is out", || status(carol, &gid) == "left");
    wait_until("bob sees two members", || members(bob, &gid) == 2);
    // A removed member is no longer counted, though her node had the message
    let (s, each) = marks(alice, &gid, &a_id);
    assert_eq!(
        (s["delivered_to"].clone(), s["recipients"].clone()),
        (1.into(), 1.into()),
        "{s}"
    );
    assert_eq!(each, [("bob".to_string(), "delivered".to_string())]);
    assert_eq!(
        lines(alice, &gid).last().map(String::as_str),
        Some("removed:carol")
    );
    assert_eq!(
        lines(carol, &gid).last().map(String::as_str),
        Some("removed:you")
    );
    let before = texts(carol, &gid);

    alice.json(&["group", "send", &gid, "after carol left"]);
    bob.json(&["group", "send", &gid, "bob after carol left"]);
    for n in [alice, bob] {
        wait_until(&format!("{} has both new texts", n.name), || {
            let t = texts(n, &gid);
            t.iter().any(|x| x == "after carol left")
                && t.iter().any(|x| x == "bob after carol left")
        });
    }
    // Carol's node is reachable all along (its link with Alice is up): it is the group that gives it nothing
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(
        texts(carol, &gid),
        before,
        "nothing reaches a removed member"
    );
    let out = carol.x(&["--json", "group", "send", &gid, "still here?"]);
    assert!(!out.status.success(), "a removed member cannot write");
    carol.send("alice", "the link itself still works");
    wait_until("the 1:1 link still works", || {
        alice
            .inbox()
            .iter()
            .any(|m| m["text"] == "the link itself still works")
    });
}

/// A 600×400 PNG with a text chunk that must not survive the rebuild.
fn photo_file(dir: &std::path::Path) -> std::path::PathBuf {
    let (w, h) = (600u32, 400u32);
    let mut px = Vec::with_capacity((w * h * 3) as usize);
    for y in 0..h {
        for x in 0..w {
            px.extend_from_slice(&[(x * 255 / w) as u8, 90, (y * 255 / h) as u8]);
        }
    }
    let mut out = Vec::new();
    {
        let mut enc = png::Encoder::new(&mut out, w, h);
        enc.set_color(png::ColorType::Rgb);
        enc.set_depth(png::BitDepth::Eight);
        enc.add_text_chunk("Comment".into(), "SECRET-PLACE".into())
            .unwrap();
        let mut wr = enc.write_header().unwrap();
        wr.write_image_data(&px).unwrap();
    }
    let path = dir.join("family.png");
    std::fs::write(&path, &out).unwrap();
    path
}

/// PROTOCOL §28.8, D-175: the admin renames the group and sets its photo; every member sees the new name with a line
/// saying who changed it, and the photo only as its own node rebuilt it; a member who is not the admin can do neither.
#[test]
fn the_admin_renames_the_group_and_sets_its_photo() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob", "carol"]);
    let (alice, bob, carol) = (&ns[0], &ns[1], &ns[2]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);
    let gid = alice.json(&["group", "create", "Family"])["group_id"]
        .as_str()
        .unwrap()
        .to_string();
    for c in ["bob", "carol"] {
        wait_until(&format!("alice invites {c}"), || {
            alice
                .x(&["--json", "group", "invite", &gid, c])
                .status
                .success()
        });
    }
    for n in [bob, carol] {
        wait_until(&format!("{} is invited", n.name), || {
            status(n, &gid) == "invited"
        });
        n.json(&["group", "accept", &gid]);
    }
    for n in [alice, bob, carol] {
        wait_until(&format!("{} has three members", n.name), || {
            members(n, &gid) == 3
        });
    }

    let r = alice.json(&["group", "rename", &gid, "The Smiths"]);
    assert_eq!(r["name"], "The Smiths", "{r}");
    for n in [bob, carol] {
        wait_until(&format!("{} sees the new name", n.name), || {
            group(n, &gid).is_some_and(|g| g["name"] == "The Smiths")
        });
        let last = n.json(&["group", "messages", &gid])["messages"]
            .as_array()
            .unwrap()
            .last()
            .cloned()
            .unwrap();
        assert_eq!(last["event"]["change"], "renamed", "{last}");
        assert_eq!(last["event"]["name"], "The Smiths");
    }
    assert_eq!(
        lines(bob, &gid).last().map(String::as_str),
        Some("renamed:alice")
    );

    // Only the admin: Bob's own node refuses, and nothing changes anywhere
    let out = bob.x(&["--json", "group", "rename", &gid, "Bob's"]);
    assert!(!out.status.success(), "a member who is not the admin");
    assert!(
        String::from_utf8_lossy(&out.stdout).contains("forbidden"),
        "{}",
        String::from_utf8_lossy(&out.stdout)
    );

    let path = photo_file(root.path());
    let r = alice.json(&["group", "photo", &gid, path.to_str().unwrap()]);
    let own = r["photo"]
        .as_str()
        .expect("the admin's own photo")
        .to_string();
    for n in [bob, carol] {
        wait_until(&format!("{} has the checked photo", n.name), || {
            group(n, &gid).is_some_and(|g| g["photo"].is_string())
        });
        let id = group(n, &gid).unwrap()["photo"]
            .as_str()
            .unwrap()
            .to_string();
        let f = n.dir.join(format!("{id}.jpg"));
        let v = n.json(&["picture", "save", &id, f.to_str().unwrap()]);
        assert_eq!(v["mime"], "image/jpeg", "{v}");
        let bytes = std::fs::read(&f).unwrap();
        assert_eq!(&bytes[..3], &[0xff, 0xd8, 0xff]);
        assert!(
            !bytes.windows(6).any(|w| w == b"SECRET"),
            "no metadata survives"
        );
        assert!(bytes.len() <= 64 * 1024);
    }
    assert!(group(alice, &gid).unwrap()["photo"] == own.as_str());
    let out = bob.x(&["--json", "group", "photo", &gid, "--remove"]);
    assert!(!out.status.success(), "a member who is not the admin");

    alice.json(&["group", "photo", &gid, "--remove"]);
    for n in [bob, carol] {
        wait_until(&format!("{} has no photo", n.name), || {
            group(n, &gid).is_some_and(|g| g["photo"].is_null())
        });
    }
    assert_eq!(
        lines(carol, &gid).last().map(String::as_str),
        Some("photo_removed:alice")
    );
}

/// One owner request (x-control/9) on a fresh connection with a held session: the final line.
fn owner(n: &Node, req: Value) -> Value {
    use std::io::{BufRead, BufReader, Write};
    let held = n.held_session();
    let mut s = std::os::unix::net::UnixStream::connect(n.dir.join("antennad.sock")).unwrap();
    let hello = serde_json::json!({"hello": {"proto": "x-control/9", "role": "owner", "session": held.token}});
    writeln!(s, "{hello}").unwrap();
    writeln!(s, "{}", serde_json::json!({ "req": req })).unwrap();
    for l in BufReader::new(s.try_clone().unwrap()).lines() {
        let v: Value = serde_json::from_str(&l.unwrap()).unwrap();
        if v.get("ok").is_some() || v.get("err").is_some() {
            drop(held);
            return v;
        }
    }
    panic!("no reply");
}

fn closeness(n: &Node, contact: &str, level: &str) {
    let r = owner(
        n,
        serde_json::json!({"cmd": "closeness_set", "contact": contact, "level": level}),
    );
    assert!(r.get("ok").is_some(), "{r}");
}

/// Groups with closeness (PROTOCOL §28, §30.1): the owner cannot invite a contact they blocked, and an invitation
/// from a blocked contact is never offered; once unblocked, the same contact's next invitation is. Negative control
/// (seen failing once): with the `GroupInvite` filter of `after_receive_blocked` removed, the first invitation showed.
#[test]
fn a_blocked_contact_neither_is_invited_nor_invites() {
    let root = tempfile::tempdir().unwrap();
    let ns = nodes(root.path(), &["alice", "bob"]);
    let (alice, bob) = (&ns[0], &ns[1]);
    pair(alice, bob, 3);
    closeness(alice, "bob", "blocked");

    let g = alice.json(&["group", "create", "Mine"]);
    let mine = g["group_id"].as_str().unwrap().to_string();
    let out = alice.x(&["--json", "group", "invite", &mine, "bob"]);
    assert!(!out.status.success(), "a blocked contact is not invited");
    assert!(
        String::from_utf8_lossy(&out.stdout).contains("blocked"),
        "{}",
        String::from_utf8_lossy(&out.stdout)
    );

    let theirs = bob.json(&["group", "create", "Bob's"])["group_id"]
        .as_str()
        .unwrap()
        .to_string();
    wait_until("bob invites alice", || {
        bob.x(&["--json", "group", "invite", &theirs, "alice"])
            .status
            .success()
    });
    // Bob's node sent it over a live loopback link: a few seconds are far more than it takes to arrive
    std::thread::sleep(Duration::from_secs(5));
    assert!(
        group(alice, &theirs).is_none(),
        "an invitation from a blocked contact is not offered"
    );

    closeness(alice, "bob", "normal");
    wait_until("bob invites alice again", || {
        bob.x(&["--json", "group", "invite", &theirs, "alice"])
            .status
            .success()
    });
    wait_until("alice sees the invitation once bob is unblocked", || {
        status(alice, &theirs) == "invited"
    });
}

/// Alice creates "Family" and adds Bob and Carol, her contacts (Bob and Carol have no link with each other).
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
        wait_until(&format!("{} sees three members", n.name), || {
            members(n, &gid) == 3
        });
    }
    gid
}

/// The member `who` as `n` sees it: its row in `members` (`who` is `you` or the contact's label).
fn member_row(n: &Node, gid: &str, who: &str) -> Value {
    group(n, gid).unwrap()["members"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| {
            if who == "you" {
                m["you"] == true
            } else {
                m["contact"] == who
            }
        })
        .cloned()
        .unwrap_or_else(|| panic!("{}: no member {who}", n.name))
}

/// The group's info page (D-197, D-198) on three daemons: the creator makes Bob an admin; Bob, who is not the
/// sequencer, renames the group and removes Carol, whom he has no link with (the sequencer commits it); Bob reads
/// Alice's message and her count says so; Bob blocks the group and is out; a link made for the group makes Dave, a
/// stranger, Alice's contact with no request (D-206), and his node asks him at once whether to join, with the group's
/// name and member count; he is in after his Join (D-197, amended 2026-12-07), while an invitation to another group of
/// Alice's waits in his list as an ordinary one.
#[test]
fn admins_read_marks_block_and_a_link_to_join() {
    // A link invite waits for its joiner relay only: a local relay
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns: Vec<Node> = ["alice", "bob", "carol", "dave"]
        .iter()
        .map(|n| {
            let mut x = Node::new(root.path(), n, Net::LocalRelay(relay.url.clone()));
            x.start();
            x.init();
            x
        })
        .collect();
    let (alice, bob, carol, dave) = (&ns[0], &ns[1], &ns[2], &ns[3]);
    pair(alice, bob, 3);
    pair(alice, carol, 3);
    let gid = family(alice, bob, carol);
    let a = member_row(alice, &gid, "you");
    assert_eq!(
        (a["admin"].as_bool(), a["creator"].as_bool()),
        (Some(true), Some(true)),
        "{a}"
    );
    assert_eq!(
        member_row(alice, &gid, "bob")["admin"],
        Value::Null,
        "not an admin yet"
    );
    // Only an admin makes admins
    let out = carol.x(&["--json", "group", "admin", &gid, "alice", "--revoke"]);
    assert!(!out.status.success(), "carol is no admin");

    alice.json(&["group", "admin", &gid, "bob"]);
    wait_until("bob is an admin on his node", || {
        member_row(bob, &gid, "you")["admin"] == true && group(bob, &gid).unwrap()["admin"] == true
    });
    wait_until("carol sees an admin besides alice", || {
        group(carol, &gid).unwrap()["members"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|m| m["admin"] == true)
            .count()
            == 2
    });
    wait_until("the line on carol's node", || {
        lines(carol, &gid)
            .iter()
            .any(|l| l.starts_with("admin_added:"))
    });

    // Bob renames; Carol gets it through Alice
    bob.json(&["group", "rename", &gid, "Family 2"]);
    wait_until("carol sees the new name", || {
        group(carol, &gid).unwrap()["name"] == "Family 2"
    });

    // Read marks: Bob reads Alice's message, Alice sees it
    alice.json(&["group", "send", &gid, "dinner at 8"]);
    wait_until("bob has the text", || {
        texts(bob, &gid).contains(&"dinner at 8".into())
    });
    let (id, _) = {
        let m = bob.json(&["group", "messages", &gid, "--limit", "100"])["messages"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["text"] == "dinner at 8")
            .cloned()
            .unwrap();
        (m["id"].as_str().unwrap().to_string(), ())
    };
    let r = bob.json(&["group", "read", &gid, &id]);
    assert_eq!(r["state"], "told", "{r}");
    let r = bob.json(&["group", "read", &gid, &id]);
    assert_eq!(r["state"], "nothing", "told once: {r}");
    wait_until("alice sees bob read it", || {
        own_message(alice, &gid, "dinner at 8").1["read_by"] == 1
    });
    let (s, each) = marks(alice, &gid, &id);
    assert!(each.contains(&("bob".into(), "read".into())), "{s}");
    assert!(
        s["members"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["read_at"].is_u64()),
        "{s}"
    );

    // Bob removes Carol, whom he has no link with: by member ID; Alice commits it
    let carol_id = member_row(carol, &gid, "you")["member_id"]
        .as_str()
        .unwrap()
        .to_string();
    bob.json(&["group", "remove", &gid, &carol_id[..16]]);
    wait_until("carol is out", || status(carol, &gid) == "left");
    wait_until("alice sees two members", || members(alice, &gid) == 2);
    // The creator cannot be removed or demoted
    let out = bob.x(&["--json", "group", "remove", &gid, "alice"]);
    assert!(!out.status.success());

    // Bob blocks the group: he leaves, it stays listed as blocked
    let v = bob.json(&["group", "block", &gid]);
    assert_eq!(v["blocked"], true, "{v}");
    assert_eq!(v["muted"], true, "{v}");
    wait_until("bob is out", || status(bob, &gid) == "left");
    wait_until("alice is alone", || members(alice, &gid) == 1);

    // A link to join: Dave, a stranger, opens it; he is Alice's contact and in the group at once
    let out = bob.owner(&["invite", "--detach", "--kind", "link", "--group", &gid]);
    assert!(
        !out.status.success(),
        "only the creator makes a group's link"
    );
    assert!(
        String::from_utf8_lossy(&out.stdout).contains("forbidden")
            || String::from_utf8_lossy(&out.stdout).contains("read_only"),
        "{out:?}"
    );
    let v = alice.owner_json(&[
        "invite", "--detach", "--kind", "link", "--trust", "2", "--group", &gid,
    ]);
    assert_eq!(v["type"], "invite_created", "{v}");
    let link = v["link"].as_str().unwrap().to_string();
    let mut cmd = dave.cmd();
    cmd.args([
        "--json",
        "join",
        &link,
        "--trust",
        "2",
        "--label",
        "alice",
        "--connect-timeout",
        "10s",
        "--no-wait",
        "--password-stdin",
    ]);
    let mut p = Proc::spawn(cmd);
    p.write_line(&dave.password);
    let _ = p.finish(T);
    // A shared link is consent (D-206): Dave is an active contact on Alice's node, with no request to accept
    let mut dave_label = String::new();
    wait_until("alice has dave as an active contact", || {
        let c = alice.json(&["contacts"]);
        let new: Vec<&Value> = c["contacts"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|c| c["label"] != "bob" && c["label"] != "carol")
            .collect();
        match new.as_slice() {
            [d] if d["state"] == "active" => {
                dave_label = d["label"].as_str().unwrap().to_string();
                true
            }
            _ => false,
        }
    });
    assert_eq!(
        alice.json(&["requests"])["requests"],
        serde_json::json!([]),
        "no message request"
    );
    // Dave's node asks him: "Join group Family 2? 1 member"; nothing joins before his Join
    wait_until("dave is asked", || status(dave, &gid) == "invited");
    let v = group(dave, &gid).unwrap();
    assert_eq!(
        (v["by_link"].as_bool(), v["invited_members"].as_u64()),
        (Some(true), Some(1)),
        "{v}"
    );
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(status(dave, &gid), "invited", "not in before his Join");
    assert_eq!(members(alice, &gid), 1);
    dave.json(&["group", "accept", &gid]);
    wait_until("dave is in", || {
        status(dave, &gid) == "member" && members(dave, &gid) == 2 && members(alice, &gid) == 2
    });
    assert_eq!(
        group(dave, &gid).unwrap()["by_link"],
        Value::Null,
        "only a pending invitation"
    );
    assert_eq!(group(dave, &gid).unwrap()["name"], "Family 2");
    alice.json(&["group", "send", &gid, "welcome, dave"]);
    wait_until("dave has alice's next message", || {
        texts(dave, &gid).contains(&"welcome, dave".into())
    });

    // One link, one group: Alice's invitation to another group waits for Dave
    let work = alice.json(&["group", "create", "Work"])["group_id"]
        .as_str()
        .unwrap()
        .to_string();
    alice.json(&["group", "invite", &work, &dave_label]);
    wait_until("dave sees the invitation", || {
        status(dave, &work) == "invited"
    });
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(status(dave, &work), "invited", "it waits for dave");
    assert_eq!(
        group(dave, &work).unwrap()["by_link"],
        Value::Null,
        "not asked about"
    );
    assert_eq!(members(alice, &work), 1);
}

/// A plain contact link cannot put the person into a group (D-197 as amended 2026-12-07): Alice's node, modified to
/// flag every invitation as the one of the link Dave opened (`--test-pairing-tamper group_by_link`, debug builds),
/// invites him over her ordinary link; his node asks him, and he is in only after his Join. Declined, a second group
/// flagged over the same link is an ordinary invitation, not a second question. Negative control: with `on_invite`
/// accepting the link's group itself (the earlier behaviour), Dave was a member within seconds.
#[test]
fn a_plain_contact_links_sender_cannot_put_the_person_into_a_group() {
    let relay = LocalRelay::start();
    let root = tempfile::tempdir().unwrap();
    let ns: Vec<Node> = [
        ("alice", &["--test-pairing-tamper", "group_by_link"][..]),
        ("dave", &[][..]),
    ]
    .iter()
    .map(|(n, args)| {
        let mut x = Node::new(root.path(), n, Net::LocalRelay(relay.url.clone()));
        x.extra_args = args.iter().map(|a| a.to_string()).collect();
        x.start();
        x.init();
        x
    })
    .collect();
    let (alice, dave) = (&ns[0], &ns[1]);
    let strangers = alice.json(&["group", "create", "Strangers"])["group_id"]
        .as_str()
        .unwrap()
        .to_string();
    // Dave opens Alice's ordinary link: no group in it
    let v = alice.owner_json(&["invite", "--detach", "--kind", "link", "--trust", "2"]);
    let link = v["link"].as_str().unwrap().to_string();
    let mut cmd = dave.cmd();
    cmd.args([
        "--json",
        "join",
        &link,
        "--trust",
        "2",
        "--label",
        "alice",
        "--connect-timeout",
        "10s",
        "--no-wait",
        "--password-stdin",
    ]);
    let mut p = Proc::spawn(cmd);
    p.write_line(&dave.password);
    let _ = p.finish(T);
    let mut dave_label = String::new();
    wait_until("alice has dave as an active contact", || {
        let c = alice.json(&["contacts"]);
        match c["contacts"].as_array().unwrap().as_slice() {
            [d] if d["state"] == "active" => {
                dave_label = d["label"].as_str().unwrap().to_string();
                true
            }
            _ => false,
        }
    });
    alice.json(&["group", "invite", &strangers, &dave_label]);
    wait_until("the invitation reaches dave", || {
        !status(dave, &strangers).is_empty()
    });
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(
        status(dave, &strangers),
        "invited",
        "it waits for dave's Join"
    );
    assert_eq!(members(alice, &strangers), 1);
    assert_eq!(
        group(dave, &strangers).unwrap()["by_link"],
        true,
        "asked about"
    );

    // Declined; another group flagged over the same link waits in the list, without a second question
    dave.json(&["group", "decline", &strangers]);
    wait_until("dave declined", || group(dave, &strangers).is_none());
    let more = alice.json(&["group", "create", "More"])["group_id"]
        .as_str()
        .unwrap()
        .to_string();
    alice.json(&["group", "invite", &more, &dave_label]);
    wait_until("dave sees it", || !status(dave, &more).is_empty());
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(status(dave, &more), "invited", "it waits for dave");
    assert_eq!(
        group(dave, &more).unwrap()["by_link"],
        Value::Null,
        "one question per link"
    );
    assert_eq!(members(alice, &more), 1);
}
