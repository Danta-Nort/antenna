// SPDX-License-Identifier: AGPL-3.0-only
//! "Groups: no" (D-233) with real daemons: a service node (`--service-address`) and a node started with `--no-groups`
//! decline every group invitation by themselves, are never members, and refuse `group_accept` and `group_create`; the
//! inviter hears the decline. A service node started with `--groups` and an ordinary node still join.
//!
//! Run: `cargo build -p antennad -p antenna-cli && cargo test -p antenna-cli --test groups_off`.

#![cfg(unix)]

mod common;

use std::time::{Duration, Instant};

use common::*;
use serde_json::Value;

const T: Duration = Duration::from_secs(60);

fn node(root: &std::path::Path, name: &str, extra: &[&str]) -> Node {
    let mut x = Node::new(root, name, Net::Local);
    x.extra_args = extra.iter().map(|s| s.to_string()).collect();
    x.start();
    x.init();
    x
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

fn members(n: &Node, gid: &str) -> Vec<String> {
    group(n, gid)
        .map(|g| {
            g["members"]
                .as_array()
                .unwrap()
                .iter()
                .map(|m| m["contact"].as_str().unwrap_or("").to_string())
                .collect()
        })
        .unwrap_or_default()
}

/// Alice invites until her node knows the contact takes groups (its features come with a connection).
fn invite(alice: &Node, gid: &str, who: &str) {
    wait_until(&format!("alice invites {who}"), || {
        alice
            .x(&["--json", "group", "invite", gid, who])
            .status
            .success()
    });
}

#[test]
fn a_node_without_groups_declines_by_itself_and_an_ordinary_one_joins() {
    let root = tempfile::tempdir().unwrap();
    let alice = node(root.path(), "alice", &[]);
    let svc = node(root.path(), "svc", &["--service-address", "3"]);
    let off = node(root.path(), "off", &["--no-groups"]);
    let joins = node(
        root.path(),
        "joins",
        &["--service-address", "3", "--groups"],
    );
    let carol = node(root.path(), "carol", &[]);
    for n in [&svc, &off, &joins, &carol] {
        pair(&alice, n, 3);
    }

    let g = alice.json(&["group", "create", "Family"]);
    let gid = g["group_id"].as_str().unwrap().to_string();
    // The two without groups: each declines by itself, and the inviter hears it as a person's decline
    for who in ["svc", "off"] {
        invite_and_hear_the_decline(&alice, &gid, who);
    }
    for who in ["joins", "carol"] {
        invite(&alice, &gid, who);
    }

    // The ones that take groups join; the two without never do, nor do they keep the invitation
    for n in [&joins, &carol] {
        wait_until(&format!("{} sees the invitation", n.name), || {
            status(n, &gid) == "invited"
        });
        let a = n.json(&["group", "accept", &gid]);
        assert_eq!(a["status"], "joining", "{a}");
    }
    wait_until("alice has three members", || {
        members(&alice, &gid).len() == 3
    });
    for n in [&svc, &off] {
        assert_eq!(status(n, &gid), "", "{} keeps no invitation", n.name);
        // Asked by hand: refused, and no group of its own either
        let out = n.x(&["--json", "group", "accept", &gid]);
        assert!(!out.status.success(), "{out:?}");
        let out = n.x(&["--json", "group", "create", "Mine"]);
        assert!(!out.status.success(), "{out:?}");
        assert!(
            String::from_utf8_lossy(&out.stdout).contains("forbidden")
                || String::from_utf8_lossy(&out.stderr).contains("no groups"),
            "{out:?}"
        );
        assert!(
            n.json(&["group", "list"])["groups"]
                .as_array()
                .unwrap()
                .is_empty()
        );
    }
    let names = members(&alice, &gid);
    assert!(!names.iter().any(|m| m == "svc" || m == "off"), "{names:?}");

    // Invited again: declined again (the decline left no pending invitation behind at the inviter)
    invite_and_hear_the_decline(&alice, &gid, "svc");
    assert_eq!(status(&svc, &gid), "");
}

/// Alice's subscription is open before she invites `who`, and hears the group's `declined`.
fn invite_and_hear_the_decline(alice: &Node, gid: &str, who: &str) {
    let mut events = Proc::spawn({
        let mut c = alice.cmd();
        c.args(["--json", "events"]);
        c
    });
    events.event("subscribed", T);
    invite(alice, gid, who);
    events.wait_for(&format!("{who} declines"), T, |e| events_declined(e, gid));
    let _ = events.child.kill();
}

fn events_declined(e: &Value, gid: &str) -> bool {
    e["kind"] == "group" && e["group_id"] == gid && e["change"] == "declined"
}
